defmodule CommaWeb.LocalRecommendationFlowProactiveTest do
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

  setup do: setup_local_recommendation_flow!()

  defmodule ThreadLLM do
    def complete_stream(messages, _tools, _delta, _opts) do
      input = Jason.decode!(List.last(messages).content)
      callback = SystemsRuntime.get_env(:comma_web, :due_thread_response)

      case callback.(input) do
        {:error, _} = error -> error
        answer -> {:final, Jason.encode!(answer)}
      end
    end
  end

  describe "silent due threads" do
    setup do
      f = withdrawal_fixture!()
      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, true)
      SystemsRuntime.put_env(:salix_agent, :llm, ThreadLLM)
      now = SystemsClock.utc_now()

      zone =
        Enum.find(
          ~w(Asia/Shanghai Europe/Paris America/Chicago Pacific/Honolulu),
          &(DateTime.shift_zone!(now, &1).hour in 10..19)
        )

      profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
      profile = Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: zone))
      today = DateTime.to_date(DateTime.shift_zone!(now, zone))
      group = f.workspace["default_group_id"]
      {:ok, _, _, home} = CommaWeb.HomeMail.context(f.user, %{}, group)
      {:ok, f: f, profile: profile, now: now, today: today, group: group, home: home}
    end

    test "a quiet collection wakes one overdue version once and posts to Home", c do
      thread = put_thread(c, Date.add(c.today, -1))
      Comma.Repo.update!(Ecto.Changeset.change(thread, next_recheck_at: nil))
      respond("interrupt")
      original!(c, thread)
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert_received {:screened, %{"priorAttention" => %{"daysOverdue" => 1}}}
      assert [message] = reminders(c)
      assert [%{"text" => text}] = message["content"]
      assert text =~ "Approve the release"
      {review, ctx, _} = due_command(c, thread)
      assert {:error, {:brief_coverage_changed, [_]}} = append_stale_brief(c, ctx, review)
      assert deferred?(c, thread)
      assert [] = poll(c)
      assert [^message] = reminders(c)
    end

    test "an old undated thread and a future date never wake a check", c do
      put_thread(c, nil)
      assert [] = poll(c)
      put_thread(c, Date.add(c.today, 1))
      assert [] = poll(c)
      assert [] = reminders(c)
    end

    test "a different profile with the same source and URL cannot wake or settle here", c do
      {:ok, user} =
        Comma.Accounts.create_user(%{
          "email" => "other-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = Comma.WorkspaceTestSupport.create_ready_workspace!(user)
      {:ok, other} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])

      other =
        Comma.Repo.update!(
          Ecto.Changeset.change(other,
            sources: c.profile.sources,
            timezone: c.profile.timezone
          )
        )

      foreign = put_thread(%{c | profile: other}, c.today)
      assert [] = poll(c)
      own = put_thread(c, c.today)
      respond("briefing")
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert_received {:screened, %{"id" => id, "priorAttention" => %{"daysOverdue" => 0}}}
      assert id == own.id
      assert deferred?(c, own)
      assert [^foreign] = Comma.OpenThreads.due_for_recheck(other, c.now)
    end

    test "Home deduplicates a retry after the review write rolls back", c do
      thread = put_thread(c, c.today)
      respond("interrupt")
      original!(c, thread)
      assert [job] = poll(c)

      assert {:error, :lost_write} =
               Comma.Repo.transaction(fn ->
                 assert :ok = run_check(job)
                 Comma.Repo.rollback(:lost_write)
               end)

      assert [^thread] = Comma.OpenThreads.due_for_recheck(c.profile, c.now)
      assert [message] = reminders(c)
      assert :ok = run_check(job)
      assert [^message] = reminders(c)
      assert deferred?(c, thread)
      assert [] = poll(c)
    end

    test "one job screens at most three threads and leaves the rest due", c do
      for n <- 1..4, do: put_thread(c, c.today, "release-#{n}")
      respond("briefing")
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert [_] = Comma.OpenThreads.due_for_recheck(c.profile, c.now)
      assert [next] = poll(c)
      assert :ok = run_check(next)
      assert [] = poll(c)
    end

    test "a verified closure never reaches screening or Home", c do
      thread = put_thread(c, c.today)
      assert [job] = poll(c)
      %{url: url} = approval!(c, c.f.account)

      SystemsRuntime.put_env(:comma_web, :due_thread_response, fn %{"openThreads" => [_]} ->
        %{"closes" => [%{"id" => thread.id, "evidence_url" => url}]}
      end)

      assert :ok = run_check(job)
      assert %{status: "resolved", next_recheck_at: nil} = Comma.Repo.reload!(thread)
      assert [] = reminders(c)
    end

    test "a failed review applies a short retry without spending the day", c do
      thread = put_thread(c, c.today)
      assert [job] = poll(c)

      SystemsRuntime.put_env(:comma_web, :due_thread_response, fn _ ->
        {:error, %{"category" => "transport"}}
      end)

      assert match?({:error, {:model_error, _}}, run_check(job))
      assert_short_retry(c, thread)
      assert [] = reminders(c)
    end

    for review <- [%{"message" => ""}, %{"closes" => [nil]}, %{"closes" => [%{"id" => "A"}]}] do
      @tag review: review
      test "incomplete review #{inspect(review)} defers screening for an hour", c do
        thread = put_thread(c, c.today)
        assert [job] = poll(c)
        owner = SystemsRuntime.Proc.self()

        SystemsRuntime.put_env(:comma_web, :due_thread_response, fn input ->
          if input["candidates"], do: SystemsRuntime.Proc.send(owner, :screened)
          c.review
        end)

        assert {:error, :incomplete_thread_review} = run_check(job)
        refute_received :screened
        assert_short_retry(c, thread)
        assert [] = reminders(c)
      end
    end

    test "a source failure after enqueue cannot consume a review", c do
      thread = put_thread(c, c.today)
      assert [job] = poll(c)

      state =
        Comma.Repo.get_by!(Comma.Data.MemberSourceState,
          profile_id: c.profile.id,
          source_id: c.f.account
        )

      Comma.Repo.update!(Ecto.Changeset.change(state, failure: %{"class" => "timeout"}))
      assert :ok = run_check(job)
      assert Comma.Repo.reload!(thread) == thread
      assert [] = reminders(c)
      assert [_] = poll(c)
    end

    test "an incomplete screen backs off without spending the day", c do
      thread = put_thread(c, c.today)
      assert [job] = poll(c)
      respond("unclear")
      assert :ok = run_check(job)
      assert_received {:screened, _}
      assert_short_retry(c, thread)
      assert [] = reminders(c)
    end

    test "a committed morning brief covers its version even after a lost cooldown", c do
      thread = put_thread(c, c.today)
      assert [job] = poll(c)

      assert {:error, :lost_write} =
               Comma.Repo.transaction(fn ->
                 assert {:ok, :delivered} =
                          CommaWeb.ProactiveMorningBrief.deliver(
                            c.f.workspace,
                            c.profile,
                            %{id: "scheduled", trigger: "schedule"},
                            "en",
                            use_llm: false
                          )

                 Comma.Repo.rollback(:lost_write)
               end)

      assert [^thread] = Comma.OpenThreads.due_for_recheck(c.profile, c.now)
      assert :ok = run_check(job)
      assert deferred?(c, thread)
      assert [] = reminders(c)
      assert [] = poll(c)
    end

    for change <- [:quiet, :off, :rescheduled, :dismissed] do
      @tag change: change
      test "rechecks #{change} after screening", c do
        thread = put_thread(c, c.today)
        original!(c, thread)
        assert [job] = poll(c)

        respond("interrupt", fn ->
          case c.change do
            :off ->
              SalixIM.ConversationServer.configure_proactive(
                c.group,
                c.home,
                c.profile.user_id,
                false,
                "off"
              )

            :quiet ->
              now = SystemsClock.system_time(:millisecond)

              SalixIM.ConversationServer.configure_proactive_quiet_window(
                c.group,
                c.home,
                c.profile.user_id,
                %{"from_ms" => now - 1, "until_ms" => now + 60_000, "request_id" => "quiet"}
              )

            :rescheduled ->
              put_thread(c, Date.add(c.today, -1))

            :dismissed ->
              Comma.OpenThreads.set_status(c.profile.id, thread.id, "dismissed")
          end
        end)

        assert :ok = run_check(job)
        assert_received {:screened, _}
        assert [] = reminders(c)
        updated = Comma.Repo.reload!(thread)

        case c.change do
          :rescheduled ->
            assert updated.due_on == Date.add(c.today, -1)
            assert [^updated] = Comma.OpenThreads.due_for_recheck(c.profile, c.now)

          :dismissed ->
            assert updated.status == "dismissed"

          _ ->
            assert updated.next_recheck_at == thread.next_recheck_at
        end
      end
    end

    test "a due delivery excludes both the thread and its active Home entry from the brief", c do
      thread = put_thread(c, c.today)
      respond("interrupt")
      original!(c, thread)
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert {:ok, :empty} = brief(c)
      assert [_] = reminders(c)
    end

    test "a due delivery between brief projection and append invalidates the brief", c do
      thread = put_thread(c, c.today)
      respond("interrupt")
      original!(c, thread)
      assert [job] = poll(c)
      reads = :atomics.new(1, [])

      automatic = fn _, _ ->
        if :atomics.add_get(reads, 1, 1) == 2, do: assert(:ok = run_check(job))
        {:ok, true}
      end

      assert {:ok, :empty} = brief(c, automatic_fn: automatic)
      assert [_] = reminders(c)
    end

    test "a brief committed while screening blocks the scheduled reminder", c do
      thread = put_thread(c, c.today)
      original!(c, thread)
      assert [job] = poll(c)
      respond("interrupt", fn -> assert {:ok, :delivered} = brief(c) end)
      assert :ok = run_check(job)
      assert_received {:screened, _}
      assert [] = reminders(c)
      assert deferred?(c, thread)
    end

    test "a meeting defers a due reminder through the two-minute buffer", c do
      thread = put_thread(c, c.today)
      respond("interrupt")
      original!(c, thread)
      assert [job] = poll(c)
      finish = DateTime.add(c.now, 900, :second)

      Comma.Repo.insert!(%Comma.Data.MemberSourceState{
        profile_id: c.profile.id,
        source_id: "cal",
        toolkit: "googlecalendar",
        current_keys: ["event"],
        attempted_at: c.now,
        collected_at: c.now,
        baseline_at: c.now
      })

      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: c.profile.id,
        source_id: "cal",
        toolkit: "googlecalendar",
        item_key: "event",
        title: "Review",
        excerpt: "Sync",
        url: "https://example.com/event",
        facts: %{
          "start" => DateTime.to_iso8601(DateTime.add(c.now, -600, :second)),
          "end" => DateTime.to_iso8601(finish)
        },
        context: %{"status" => "confirmed"},
        fingerprint: "v1",
        baseline: true,
        first_seen_at: c.now,
        last_seen_at: c.now,
        changed_at: c.now
      })

      assert :ok = run_check(job)
      assert [] = reminders(c)
      next = Comma.Repo.reload!(thread).next_recheck_at

      assert DateTime.to_unix(next, :millisecond) ==
               DateTime.to_unix(finish, :millisecond) + 120_000

      assert put_thread(c, c.today).next_recheck_at == next
      assert [] = Comma.OpenThreads.due_for_recheck(c.profile, c.now)
      assert [_] = Comma.OpenThreads.due_for_recheck(c.profile, next)
    end

    test "failed screens yield their slots to the fourth thread", c do
      for n <- 1..3, do: put_thread(c, Date.add(c.today, -1), "old-#{n}")
      fourth = put_thread(c, c.today)
      respond("unclear")
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert [^fourth] = Comma.OpenThreads.due_for_recheck(c.profile, c.now)
      respond("briefing")
      assert [next] = poll(c)
      assert :ok = run_check(next)
      assert deferred?(c, fourth)
      assert [] = poll(c)

      assert [_, _, _] =
               Comma.OpenThreads.due_for_recheck(c.profile, DateTime.add(c.now, 65, :minute))
    end

    test "ledger failures retain billing and provider classifications", c do
      thread = put_thread(c, c.today)

      for reason <- [:insufficient_credits, {:provider_unavailable, "rate_limit", 15_000}] do
        Comma.Repo.update!(
          Ecto.Changeset.change(Comma.Repo.reload!(thread), next_recheck_at: nil)
        )

        assert {:error, ^reason} =
                 CommaWeb.ProactiveMorningBrief.review_due_threads(
                   c.f.workspace,
                   c.profile,
                   "en",
                   screen_limit: 3,
                   llm_fn: fn _, _ -> {:error, reason} end
                 )

        assert_short_retry(c, thread)
      end
    end

    test "a failure of the target source blocks closure from another healthy source", c do
      thread = put_thread(c, c.today)
      assert [job] = poll(c)
      second = Map.put(hd(c.profile.sources), "connectionId", "other")
      Comma.Repo.update!(Ecto.Changeset.change(c.profile, sources: [second | c.profile.sources]))

      Comma.Repo.insert!(%Comma.Data.MemberSourceState{
        profile_id: c.profile.id,
        source_id: "other",
        toolkit: "slack",
        current_keys: ["confirmation"],
        attempted_at: c.now,
        collected_at: c.now,
        baseline_at: c.now
      })

      %{url: url} = approval!(c, "other")

      SystemsRuntime.put_env(:comma_web, :due_thread_response, fn %{"openThreads" => [_]} ->
        state =
          Comma.Repo.get_by!(Comma.Data.MemberSourceState,
            profile_id: c.profile.id,
            source_id: c.f.account
          )

        Comma.Repo.update!(Ecto.Changeset.change(state, failure: %{"class" => "timeout"}))
        %{"closes" => [%{"id" => thread.id, "evidence_url" => url}]}
      end)

      assert :ok = run_check(job)
      assert Comma.Repo.reload!(thread) == thread
      assert [] = reminders(c)
    end

    test "a denied research query delays only the failed version", c do
      thread = put_thread(c, c.today)

      original!(c, thread)
      matter = candidate(c, thread)
      owner = SystemsRuntime.Proc.self()

      env = %{
        slack_search_telemetry: true,
        slack_search: fn _ ->
          SystemsRuntime.Proc.send(owner, :no_grant)
          {:slack_search_result, [], %{outcome: "no_grant", duration_ms: 0}}
        end
      }

      ports = fn _ ->
        %{
          decide: :skip,
          sources: %{research_env: fn _ -> env end},
          llm: fn input, _ ->
            if input["research"] do
              {:ok, %{"id" => thread.id, "decision" => "briefing", "role" => "reference"}}
            else
              {:ok,
               %{
                 "id" => thread.id,
                 "decision" => "investigate",
                 "queries" => [%{"source" => "slack_search", "query" => "approval"}]
               }}
            end
          end
        }
      end

      assert {:ok, [{item, result}], _} =
               CommaWeb.ProactiveCheck.screen_batch_with_fallback([matter], %{}, ports, %{}, fn ->
                 :none
               end)

      assert_received :no_grant

      assert [] =
               CommaWeb.ProactiveCheck.Closure.settle_screened(
                 nil,
                 c.home,
                 c.profile,
                 nil,
                 item,
                 result,
                 c.now
               )

      assert_short_retry(c, thread)
    end

    for source <- [:junk, :missing] do
      @tag source: source
      test "assigned reminder research stays local when the original is #{source}", c do
        thread = put_thread(c, c.today)
        assert [job] = poll(c)

        if c.source == :junk do
          row = original!(c, thread)
          Comma.Repo.update!(Ecto.Changeset.change(row, facts: %{"trust" => "untrusted"}))
        end

        respond("briefing")
        assert :ok = run_check(job)
        assert_received {:screened, item}
        assert CommaWeb.ProactiveTrust.allowed_research_sources(item) == ~w(memory pool)
      end
    end

    test "Home checks the quiet deadline and a newly configured window at reservation", c do
      now = DateTime.to_unix(c.now, :millisecond)

      command = %{
        "action" => "present",
        "automatic" => true,
        "key" => "thread",
        "account_id" => c.f.account,
        "thread_id" => "release",
        "message_id" => "due:today",
        "text" => "Approve the release",
        "request_id" => "due",
        "present_before_ms" => now
      }

      {:ok, _, ctx, _} = CommaWeb.HomeMail.context(c.f.user, %{}, c.group)

      reserve = fn cmd ->
        SalixIM.ConversationServer.mail_interaction(
          c.group,
          c.home,
          c.profile.user_id,
          ctx.agent_id,
          cmd
        )
      end

      assert {:error, :withdrawn} = reserve.(command)

      SalixIM.ConversationServer.configure_proactive_quiet_window(
        c.group,
        c.home,
        c.profile.user_id,
        %{"from_ms" => now - 1, "until_ms" => now + 60_000, "request_id" => "quiet"}
      )

      assert {:error, :withdrawn} = reserve.(%{command | "present_before_ms" => now + 90_000})
    end

    test "a failed due enqueue is visible and leaves work for the next poll", c do
      put_thread(c, c.today)

      assert {:error, :due_enqueue_failed} =
               CommaWeb.MemberSourceIngest.ingest(c.f.workspace, c.profile.user_id,
                 proactive: true,
                 enqueue_due: fn _, _ -> {:error, :unavailable} end
               )

      assert [_] = poll(c)
    end

    test "a timed-out presentation releases the DB before waiting and excludes a queued brief",
         c do
      thread = put_thread(c, c.today)
      {review, ctx, command} = due_command(c, thread)
      {:ok, actor} = SalixIM.ConversationPlacement.ensure_started(c.group, c.home, [])

      result =
        CommaWeb.ProactiveMorningBrief.while_due(c.f.workspace, c.profile, review, fn ->
          :ok = SystemsRuntime.Server.suspend(actor)

          try do
            assert {:timeout, _} =
                     catch_exit(
                       SystemsRuntime.Server.call(
                         actor,
                         {:mail_interaction, c.profile.user_id, ctx.agent_id, command},
                         1
                       )
                     )

            {:ok, Comma.Repo.in_transaction?()}
          after
            :ok = SystemsRuntime.Server.resume(actor)
          end
        end)

      assert {:ok, false} = result
      assert {:error, _} = append_stale_brief(c, ctx, review)
      assert [_] = reminders(c)
      assert {:ok, :empty} = brief(c)
    end

    test "a queued presentation cannot follow a committed brief covering its version", c do
      thread = put_thread(c, c.today)
      {_review, ctx, command} = due_command(c, thread)
      assert {:ok, :delivered} = brief(c)

      assert {:error, :withdrawn} =
               SalixIM.ConversationServer.mail_interaction(
                 c.group,
                 c.home,
                 c.profile.user_id,
                 ctx.agent_id,
                 command
               )

      assert [] = reminders(c)
    end

    test "a visible direct message covers its version while the Router context is pending", c do
      thread = put_thread(c, c.today)
      {review, ctx, command} = due_command(c, thread)

      fail_insert(c, ctx, command, "idempotency:proactive-direct-ctx:")
      assert [visible] = reminders(c)
      {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(c.group, c.home)
      assert is_map(SalixIM.MailInteraction.raw_entry(conv, command["key"])["pending"])
      assert {:ok, :empty} = brief(c)
      assert {:error, _} = append_stale_brief(c, ctx, review)
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert [^visible] = reminders(c)
      assert deferred?(c, thread)
      {:ok, repaired} = SalixIM.Conversations.get_group_conversation_record(c.group, c.home)
      refute SalixIM.MailInteraction.raw_entry(repaired, command["key"])["pending"]
    end

    for replay <- [true, false] do
      @tag replay: replay
      test "a brief frees an unwritten reservation for the next version (replay: #{replay})", c do
        thread = put_thread(c, c.today)
        {_, ctx, command} = due_command(c, thread)

        present = fn cmd ->
          SalixIM.ConversationServer.mail_interaction(
            c.group,
            c.home,
            c.profile.user_id,
            ctx.agent_id,
            cmd
          )
        end

        entry = fn ->
          {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(c.group, c.home)
          SalixIM.MailInteraction.raw_entry(conv, command["key"])
        end

        fail_insert(c, ctx, command, "client_request:proactive-direct:")
        assert [] = reminders(c)
        assert is_map(entry.()["pending"])
        assert {:ok, :delivered} = brief(c)

        if c.replay do
          assert {:error, :withdrawn} = present.(command)
          refute entry.()["pending"]
        end

        assert [] = reminders(c)
        updated = put_thread(c, Date.add(c.today, -1))
        {_, _, fresh} = due_command(c, updated)
        assert {:ok, _} = present.(Map.put(fresh, "generation", entry.()["generation"]))
        assert [_] = reminders(c)
      end
    end

    test "direct interrupt withdraws if the source loses trust during screening", c do
      thread = put_thread(c, c.today)
      row = original!(c, thread)
      assert [job] = poll(c)

      respond("interrupt", fn ->
        Comma.Repo.update!(Ecto.Changeset.change(row, facts: %{"trust" => "untrusted"}))
      end)

      assert :ok = run_check(job)
      assert_received {:screened, _}
      assert [] = reminders(c)
      {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(c.group, c.home)
      assert %{} == SalixIM.MailInteraction.entries(conv)
      refute deferred?(c, thread)
    end

    test "unchanged upserts preserve expired retries behind an untouched fourth thread", c do
      upsert = fn -> for n <- 1..3, do: put_thread(c, Date.add(c.today, -1), "old-#{n}") end
      old = upsert.()
      fourth = put_thread(c, c.today)
      respond("unclear")
      assert [job] = poll(c)
      assert :ok = run_check(job)
      retries = Enum.map(old, &Comma.Repo.reload!(&1).next_recheck_at)
      SystemsClock.advance(61 * 60_000)
      assert retries == Enum.map(upsert.(), & &1.next_recheck_at)
      respond("briefing")
      assert [next] = poll(c)
      assert :ok = run_check(next)
      assert deferred?(c, fourth)
    end

    test "an hourly poll visits an untouched fourth thread before expired retries", c do
      for n <- 1..3, do: put_thread(c, Date.add(c.today, -1), "old-#{n}")
      fourth = put_thread(c, c.today)
      respond("unclear")
      assert [job] = poll(c)
      assert :ok = run_check(job)
      SystemsClock.advance(61 * 60_000)
      respond("briefing")
      assert [next] = poll(c)
      assert :ok = run_check(next)
      assert deferred?(c, fourth)
    end

    test "a raising due enqueue cannot prevent ordinary pending work", c do
      assert [] = poll(c)
      put_thread(c, c.today)
      slack = SystemsRuntime.get_env(:comma_web, :member_slack_test)

      SystemsRuntime.put_env(
        :comma_web,
        :member_slack_test,
        Map.put(slack, :direct, [c.f.approval.("721")])
      )

      assert {:error, :due_enqueue_failed} =
               CommaWeb.MemberSourceIngest.ingest(c.f.workspace, c.profile.user_id,
                 proactive: true,
                 enqueue_due: fn _, _ -> raise "queue unavailable" end
               )

      assert [_] = c.f.pending.()

      assert [%Oban.Job{args: args}] =
               Comma.Repo.all(
                 from(j in Oban.Job,
                   where:
                     j.worker == "CommaWeb.ProactiveCheck" and j.state == "available" and
                       fragment("?->>'profile_id' = ?", j.args, ^c.profile.id)
                 )
               )

      refute args["due_threads"]
    end

    for change <- [:junk, :edited, :deleted, :ambiguous, :unchanged] do
      @tag change: change
      test "research checks the original after the first model call (#{change})", c do
        thread = put_thread(c, c.today)
        row = original!(c, thread)
        matter = candidate(c, thread)
        owner = SystemsRuntime.Proc.self()

        env = %{
          github_file: fn _ ->
            SystemsRuntime.Proc.send(owner, :external_read)
            []
          end,
          memory: fn _ ->
            SystemsRuntime.Proc.send(owner, :local_read)
            []
          end
        }

        ports = fn _ ->
          %{
            decide: :skip,
            sources: %{research_env: fn _ -> env end},
            llm: fn input, _ ->
              if input["research"] do
                {:ok, %{"id" => thread.id, "decision" => "briefing", "role" => "reference"}}
              else
                case c.change do
                  :unchanged ->
                    :ok

                  :junk ->
                    Comma.Repo.update!(
                      Ecto.Changeset.change(row, facts: %{"trust" => "untrusted"})
                    )

                  :edited ->
                    Comma.Repo.update!(
                      Ecto.Changeset.change(row, excerpt: "Updated", changed_at: c.now)
                    )

                  :deleted ->
                    Comma.Repo.delete!(row)

                  :ambiguous ->
                    Comma.Repo.insert!(
                      %{row | id: nil, item_key: "second"}
                      |> Ecto.put_meta(state: :built)
                    )
                end

                {:ok,
                 %{
                   "id" => thread.id,
                   "decision" => "investigate",
                   "queries" => [
                     %{"source" => "github_file", "query" => "acme/api@main:README.md"},
                     %{"source" => "memory", "query" => "approval"}
                   ]
                 }}
              end
            end
          }
        end

        assert {:ok, _, _} =
                 CommaWeb.ProactiveCheck.screen_batch_with_fallback(
                   [matter],
                   %{},
                   ports,
                   %{},
                   fn -> :none end
                 )

        assert_received :local_read

        if c.change == :unchanged,
          do: assert_received(:external_read),
          else: refute_received(:external_read)
      end
    end

    test "a quiet decision advances only the version that was screened", c do
      thread = put_thread(c, c.today)
      respond("briefing")
      assert [job] = poll(c)
      assert :ok = run_check(job)
      assert deferred?(c, thread)
      assert [] = poll(c)
      assert [] = reminders(c)
    end
  end

  defp put_thread(c, date, key \\ "release") do
    assert {:ok, :ok} =
             Comma.OpenThreads.upsert_assigned(c.profile.id, %{
               source_id: c.f.account,
               toolkit: "slack",
               thread_key: key,
               summary: "Approve the release",
               url: "https://example.com/#{key}",
               due_on: date,
               evidence_at: DateTime.add(c.now, -8, :day)
             })

    Comma.Repo.get_by!(Comma.Data.OpenThread, profile_id: c.profile.id, thread_key: key)
  end

  defp approval!(c, source_id) do
    url = "https://example.com/approved"

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      profile_id: c.profile.id,
      source_id: source_id,
      toolkit: "slack",
      item_key: "confirmation",
      url: url,
      app: "Slack",
      title: "Release approved",
      excerpt: "Done",
      relationship: "mentioned",
      baseline: false,
      fingerprint: "v1:confirmed",
      facts: %{"messageTimestamp" => DateTime.to_iso8601(c.now)},
      attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(c.now, :millisecond)},
      first_seen_at: c.now,
      last_seen_at: c.now,
      changed_at: c.now
    })
  end

  defp candidate(c, thread) do
    CommaWeb.ProactiveCheck.due_matter(
      %{
        "id" => thread.id,
        "source_id" => thread.source_id,
        "url" => thread.url,
        "summary" => thread.summary,
        "kind" => thread.kind,
        "due_on" => Date.to_iso8601(c.today),
        "_version" => Comma.OpenThreads.review_version(thread),
        "_evidence_at_dt" => thread.evidence_at
      },
      c.profile,
      c.today
    )
  end

  defp fail_insert(c, ctx, command, prefix) do
    SalixStore.Repo.query!("""
    CREATE FUNCTION fail_due_context() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.conversation_id = '#{c.home}' AND NEW.request_identity LIKE '#{prefix}%' THEN
        RAISE EXCEPTION 'insert unavailable';
      END IF;
      RETURN NEW;
    END $$
    """)

    try do
      SalixStore.Repo.query!(
        "CREATE TRIGGER fail_due_context BEFORE INSERT ON salix_conversation_messages FOR EACH ROW EXECUTE FUNCTION fail_due_context()"
      )

      assert {:error, _} =
               SalixIM.ConversationServer.mail_interaction(
                 c.group,
                 c.home,
                 c.profile.user_id,
                 ctx.agent_id,
                 command
               )
    after
      SalixStore.Repo.query!(
        "DROP TRIGGER IF EXISTS fail_due_context ON salix_conversation_messages"
      )

      SalixStore.Repo.query!("DROP FUNCTION IF EXISTS fail_due_context()")
    end
  end

  defp due_command(c, thread) do
    {:ok, _, ctx, _} = CommaWeb.HomeMail.context(c.f.user, %{}, c.group)

    review = %{
      profile_id: c.profile.id,
      day: Date.to_iso8601(c.today),
      version: Comma.OpenThreads.review_version(thread)
    }

    id = "due:" <> review.day <> ":" <> review.version

    command = %{
      "action" => "present",
      "automatic" => true,
      "account_id" => c.f.account,
      "thread_id" => "release",
      "message_id" => id,
      "key" => SalixIM.MailInteraction.key(c.f.account, "release"),
      "request_id" => id,
      "subject" => thread.summary,
      "source_url" => thread.url,
      "pool" => "ordinary",
      "present_before_ms" => DateTime.to_unix(c.now, :millisecond) + 60_000,
      "direct_home" => %{
        "client_request_prefix" => "proactive-direct:",
        "context_key_prefix" => "proactive-direct-ctx:",
        "kind" => "ordinary",
        "metadata" => %{"proactive_direct" => true},
        "content" => [%{"type" => "text", "text" => thread.summary}]
      }
    }

    {review, ctx, command}
  end

  defp append_stale_brief(c, ctx, review) do
    SalixIM.ConversationServer.append_group_conversation_agent_message(
      c.group,
      c.home,
      ctx.agent_id,
      %{
        "client_request_id" => "proactive-morning-brief:" <> review.day,
        "content" => [%{"type" => "text", "text" => "Approve the release"}],
        "metadata" => %{
          "proactive_owner" => c.profile.user_id,
          "proactive_morning_brief" => true,
          "proactive_brief_date" => review.day,
          "proactive_thread_versions" => [review.version]
        }
      }
    )
  end

  defp original!(c, thread) do
    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      profile_id: c.profile.id,
      source_id: c.f.account,
      toolkit: "slack",
      item_key: "origin",
      title: thread.summary,
      url: thread.url,
      excerpt: "Review",
      facts: %{},
      fingerprint: "original",
      baseline: false,
      attention: %{
        "outcome" => "quiet",
        "at" => DateTime.to_unix(thread.evidence_at, :millisecond)
      },
      first_seen_at: thread.evidence_at,
      last_seen_at: thread.evidence_at,
      changed_at: thread.evidence_at
    })
  end

  defp brief(c, opts \\ []) do
    CommaWeb.ProactiveMorningBrief.deliver(
      c.f.workspace,
      c.profile,
      %{id: "scheduled", trigger: "schedule"},
      "en",
      [use_llm: false] ++ opts
    )
  end

  defp assert_short_retry(c, thread) do
    retry = Comma.Repo.reload!(thread)
    assert retry.status == "open"
    assert DateTime.diff(retry.next_recheck_at, c.now, :second) in 3600..3660
    assert [] = Comma.OpenThreads.due_for_recheck(c.profile, DateTime.add(c.now, 15, :minute))

    assert [^retry] =
             Comma.OpenThreads.due_for_recheck(c.profile, DateTime.add(c.now, 65, :minute))
  end

  defp poll(c) do
    c.f.collect.([])
    assert c.f.pending.() == []

    Comma.Repo.all(
      from(j in Oban.Job,
        where:
          j.worker == "CommaWeb.ProactiveCheck" and j.state == "available" and
            fragment("?->>'profile_id' = ?", j.args, ^c.profile.id)
      )
    )
  end

  defp run_check(job) do
    executing =
      Comma.Repo.update!(
        Ecto.Changeset.change(job,
          state: "executing",
          attempt: 1,
          attempted_at: SystemsClock.utc_now()
        )
      )

    result = CommaWeb.ProactiveCheck.perform(executing)
    if result == :ok, do: Comma.Repo.update!(Ecto.Changeset.change(executing, state: "completed"))
    result
  end

  defp reminders(c) do
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(c.group, c.home)

    Enum.filter(
      messages,
      &(&1["kind"] == "message" and get_in(&1, ["metadata", "mail_source"]) != nil)
    )
  end

  defp deferred?(c, thread) do
    tomorrow = DateTime.new!(Date.add(c.today, 1), ~T[00:00:00], c.profile.timezone)
    DateTime.compare(Comma.Repo.reload!(thread).next_recheck_at, tomorrow) == :eq
  end

  defp respond(decision, on_screen \\ fn -> :ok end) do
    owner = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:comma_web, :due_thread_response, fn
      %{"openThreads" => rows} when length(rows) in 1..3 ->
        %{"closes" => []}

      %{"candidates" => [item]} ->
        on_screen.()
        SystemsRuntime.Proc.send(owner, {:screened, item})

        %{
          "id" => item["id"],
          "decision" => decision,
          "role" => "act",
          "link" => "named",
          "message" => "Approve the release? It was due yesterday.",
          "reason" => "Still open."
        }

      _ ->
        %{}
    end)
  end

  test "member empty results skip the model and mode changes supersede queued work" do
    {user, workspace, profile, _token, _connection} = member_fixture!()
    member_response([])
    assert :ok = RecommendationRuntime.reconcile_profile(profile.id)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)

    {:ok, %{run: run}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1_789_738_000)

    {:ok, %{run: duplicate}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1_789_738_000)

    assert duplicate["id"] == run["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert DraftLLM.requests() == []

    assert {:ok, %{"snapshot" => %{"cards" => []}}} =
             Recommendations.get(user, %{}, workspace["id"])

    {:ok, %{run: queued}} = Recommendations.request_refresh(user, %{}, workspace["id"])

    # Legacy generic mode requests coerce to member; turning sources off still
    # supersedes queued work and hides the snapshot while keeping the schedule.
    assert {:ok, coerced} =
             Recommendations.set_relevance_mode(user, %{}, workspace["id"], "generic")

    assert coerced.relevance_mode == "member"

    assert {:ok, _} =
             Recommendations.update_settings(user, %{}, workspace["id"], %{
               "autoEnableNewSources" => profile.auto_enable_new_sources,
               "schedule" => %{
                 "enabled" => profile.schedule_enabled,
                 "hour" => profile.schedule_hour,
                 "minute" => profile.schedule_minute,
                 "timezone" => profile.timezone
               },
               "sources" =>
                 Enum.map(
                   profile.sources,
                   &%{"connectionId" => &1["connectionId"], "enabled" => false}
                 )
             })

    changed = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)
    assert changed.schedule_hour == profile.schedule_hour
    assert changed.timezone == profile.timezone
    assert changed.snapshot == nil
    assert {:ok, %{run: %{status: "superseded"}}} = Recommendations.run_context(queued["id"])
  end

  test "an unclear notice does not hold back the review request that arrived with it" do
    f = withdrawal_fixture!()
    f.collect.([])

    notice = %{
      "text" => "<@UCOMMALOCAL> the deploy status changed",
      "user" => "U777",
      "ts" => "800",
      "channel" => %{"id" => "D800", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D800/p800"
    }

    review = %{
      notice
      | "text" => "<@UCOMMALOCAL> can you review the notes this week?",
        "ts" => "810",
        "channel" => %{"id" => "D810", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D810/p810"
    }

    f.collect.([notice, review])

    # One check reaches the Router with the request the owner must act on.
    # The unclear notice keeps waiting for a later judgment.
    assert :ok = f.check.()
    assert [%{"agent_input" => %{content: text}}] = f.router_inputs.()
    assert text =~ "p810"
    assert f.pending.() == ["https://team.slack.com/archives/D800/p800"]
  end

  test "the Router reads a handed-over matter that no Routine briefing names yet" do
    f = withdrawal_fixture!()

    review = %{
      "text" => "<@UCOMMALOCAL> can you review the notes this week?",
      "user" => "U777",
      "ts" => "820",
      "channel" => %{"id" => "D820", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D820/p820"
    }

    f.collect.([review])
    assert :ok = f.check.()
    assert [%{"agent_input" => %{content: handoff}}] = f.router_inputs.()
    [_, evidence] = String.split(handoff, "\n", parts: 2)
    handoff = Jason.decode!(evidence)

    {:ok, agent} = SalixAgent.Control.get(f.workspace["router_agent_id"])

    ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: agent["router_session_id"],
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

    assert {:ok, %{"sources" => sources}} = CommaWeb.Proactive.state(%{}, ctx)
    assert %{"read" => read} = Enum.find(sources, &((&1["source_url"] || "") =~ "p820"))

    # The handoff names the source the Router must read before it decides.
    # That read returns the pooled evidence the check judged.
    assert {:ok, item} = CommaWeb.ProactiveRoutine.read(read["arguments"], ctx)
    assert item["url"] == "https://team.slack.com/archives/D820/p820"
    assert item["body"] =~ "review the notes"

    # The Router's decision names the same matter the check handed over.
    assert :ok = CommaWeb.ProactiveRoutine.validate_reference(handoff, item)
  end

  test "a notification on the owner's merged pull request settles in the briefing instead of staying unclear" do
    {user, workspace, profile, _token} = generation_fixture!()
    connect_github!(user, workspace)
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    source = Enum.find(profile.sources, &(&1["appId"] == "github"))
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    member_github_http!(%{notifications: []})
    group = workspace["default_group_id"]

    collect = fn ->
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    end

    url = "https://github.com/AFK-surf/Cue/pull/2718"
    item = fn -> Comma.Repo.one!(from(i in Comma.Data.MemberSourceItem, where: i.url == ^url)) end

    # The first collection is the baseline. GitHub then notifies the author
    # about activity on a pull request that is already merged, so the open
    # pull request read no longer returns it.
    collect.()

    SystemsRuntime.put_env(:comma_web, :member_github_test, %{
      notifications: [
        %{
          "id" => "thread-2718",
          "reason" => "author",
          "updated_at" => DateTime.to_iso8601(SystemsClock.utc_now()),
          "subject" => %{
            "type" => "PullRequest",
            "title" =>
              "fix(release): restart salix_store when a migration leaves it without a Repo",
            "url" => "https://api.github.com/repos/AFK-surf/Cue/pulls/2718",
            "latest_comment_url" => "https://api.github.com/repos/AFK-surf/Cue/issues/comments/9"
          },
          "repository" => %{
            "full_name" => "AFK-surf/Cue",
            "html_url" => "https://github.com/AFK-surf/Cue"
          }
        }
      ],
      subjects: %{
        "AFK-surf/Cue#2718" => %{
          "state" => "MERGED",
          "comments" => %{
            "nodes" => [
              %{
                "author" => %{"login" => "github-actions"},
                "body" => "Deployed to staging.",
                "createdAt" => DateTime.to_iso8601(SystemsClock.utc_now())
              }
            ]
          }
        }
      }
    })

    collect.()
    assert %{baseline: false, attention: nil, relationship: "notified_you"} = item.()

    # The judge sees that the work is resolved and keeps it for the briefing;
    # nothing reaches the Router and nothing waits for another judgment.
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert [{messages, [], _opts}] = DraftLLM.requests()
    [candidate] = Jason.decode!(List.last(messages).content)["candidates"]
    assert candidate["context"]["text"] =~ "state: merged"
    assert candidate["context"]["text"] =~ "Deployed to staging."
    assert %{attention: %{"outcome" => "quiet", "decision" => "briefing"}} = item.()
    assert Comma.MemberSourceItems.pending(profile.id, 24) == []
  end

  test "a credit refusal keeps arrived work pending until a later collection can judge it" do
    f = withdrawal_fixture!()
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    f.collect.([])
    f.collect.([f.approval.("900")])
    pending = f.pending.()
    assert pending != []

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, UnavailableBilling)
    assert {:error, {:billing_unavailable, "fee_control_error"}} = f.check.()
    assert f.pending.() == pending

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    # The refusal names whose check it was, so an operator finds the owner.
    # Oban runs each job in a new process; the collection above set its own IDs here.
    Logger.reset_metadata()

    log =
      ExUnit.CaptureLog.capture_log([metadata: [:user_id, :workspace_id]], fn ->
        assert {:cancel, :insufficient_credits} = f.check.()
      end)

    assert log =~ "proactive_check failed reason=:insufficient_credits"
    assert log =~ "user_id=#{f.user["id"]}"
    assert log =~ "workspace_id=#{f.workspace["id"]}"
    assert f.pending.() == pending
    assert f.router_inputs.() == []
    assert DraftLLM.requests() == []

    restore_env(:salix_agent, :llm_metering_mod, previous)
    assert :ok = f.check.()
    assert f.pending.() == []
    assert length(f.router_inputs.()) == 1
  end

  test "the daily portrait lands in the Router's user memory and the check reads it" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))

    own =
      for ts <- ["1795000300", "1795000301"],
          do: %{
            "text" => "Renewed the patrol token",
            "user" => "UCOMMALOCAL",
            "ts" => ts <> ".000001",
            "channel" => %{
              "id" => "C9",
              "name" => "alerts",
              "is_channel" => true,
              "is_private" => false
            },
            "permalink" => "https://team.slack.com/archives/C9/p#{ts}000001"
          }

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      own: own
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    agent = workspace["router_agent_id"]

    # What the Router or the owner already wrote stays.
    {:ok, event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/user.md",
        "- Lives in Shanghai.\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "seed", %{}, [event],
        storage_authorized: true
      )

    # The write is stored in the Router's workspace, which needs credits.
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-test:#{workspace["id"]}",
        source_event_id: "portrait-test:#{workspace["id"]}",
        idempotency_key: "portrait-test:#{workspace["id"]}"
      })

    assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})
    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")

    assert note =~ "- Lives in Shanghai."
    assert note =~ ~r/renews the patrol token · \d{4}-\d{2}-\d{2}/
    refute note =~ "payroll"

    assert [
             %{"text" => "About you · duty: renews the patrol token · " <> _},
             %{"text" => "Lives in Shanghai."}
           ] =
             CommaWeb.MemberPortrait.statements(Map.put(workspace, "router_agent_id", agent))
  end

  test "daily portrait refresh reads filtered personalSignals from real pool rows and isolates Slack and Web Radar" do
    {user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    outlook_source = %{
      "appId" => "outlook",
      "appName" => "Outlook",
      "toolkit" => "outlook",
      "kind" => "composio",
      "connectionId" => "conn-outlook-personal",
      "label" => "Outlook",
      "enabled" => true
    }

    gmail_source = %{
      "appId" => "gmail",
      "appName" => "Gmail",
      "toolkit" => "gmail",
      "kind" => "composio",
      "connectionId" => "conn-gmail-personal",
      "label" => "Gmail",
      "enabled" => true
    }

    {:ok, profile} =
      Recommendations.reconcile_discovered_sources(profile.id, [outlook_source, gmail_source])

    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    outlook_id = "conn-outlook-personal"
    gmail_id = "conn-gmail-personal"
    now = SystemsClock.utc_now()

    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            outlook_id => %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "subject" => %{"email" => "kai@example.com"},
              "bound" => %{"truncated" => false},
              "items" => [
                %{
                  "item_key" => "mail:steam-wishlist",
                  "toolkit" => "outlook",
                  "app" => "Outlook",
                  "url" => "https://outlook.office.com/mail/inbox/id/steam-wishlist",
                  "title" => "Steam Wishlist Sale",
                  "excerpt" => "Steam Wishlist Sale",
                  "context" => %{
                    "text" => "Hollow Knight historical low -60% and Hades II on sale."
                  },
                  "relationship" => "your_recent_inbox_and_upcoming_events",
                  "facts" => %{"messageTimestamp" => "2026-11-27T02:15:00Z"},
                  "provider_ids" => %{"messageId" => "m-steam-1"}
                },
                %{
                  "item_key" => "cal:legal-1on1",
                  "toolkit" => "outlook",
                  "app" => "Outlook",
                  "url" => "https://outlook.office.com/calendar/item/cal-legal-1",
                  "title" => "1:1 with Legal",
                  "excerpt" => "1:1 with Legal",
                  "context" => %{"text" => "Quarterly contract review"},
                  "relationship" => "your_recent_inbox_and_upcoming_events",
                  "facts" => %{"start" => "2026-11-27T04:00:00Z", "attendeeCount" => 1},
                  "provider_ids" => %{"eventId" => "ev-legal-1"}
                }
              ]
            },
            gmail_id => %{
              "toolkit" => "gmail",
              "app" => "Gmail",
              "subject" => %{"email" => "kai@example.com"},
              "bound" => %{"truncated" => false},
              "items" => [
                %{
                  "item_key" => "mail:steam-guard-otp",
                  "toolkit" => "gmail",
                  "app" => "Gmail",
                  "url" => "https://mail.google.com/mail/u/0/#inbox/steam-guard",
                  "title" => "Steam Guard",
                  "excerpt" => "Steam Guard",
                  "context" => %{"text" => "Your verification code is 849201 to sign in."},
                  "relationship" => "awaiting_your_reply",
                  "facts" => %{"messageTimestamp" => "2026-11-27T02:20:00Z"},
                  "provider_ids" => %{"messageId" => "m-otp-1"}
                }
              ]
            }
          },
          failed: %{}
        },
        [outlook_id, gmail_id],
        now
      )

    # DB-backed personal_signals/1 reads real context["text"] and excludes calendar + body OTPs.
    signals = CommaWeb.MemberPortrait.personal_signals(profile)
    assert [single] = signals
    assert single["title"] == "Steam Wishlist Sale"
    assert single["excerpt"] =~ "Hollow Knight historical low"
    refute Enum.any?(signals, &(&1["title"] =~ "Legal" or &1["title"] =~ "Steam Guard"))

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(now, 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-interest-e2e:#{workspace["id"]}",
        source_event_id: "portrait-interest-e2e:#{workspace["id"]}",
        idempotency_key: "portrait-interest-e2e:#{workspace["id"]}"
      })

    assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})
    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
    assert note =~ "About you · interest: follows Steam indie wishlist discounts"
    assert note =~ "term:Steam"
    assert note =~ "term:Hollow Knight"
    refute note =~ "term:sale"

    statements = CommaWeb.MemberPortrait.statements(Map.put(workspace, "router_agent_id", agent))
    targets = CommaWeb.MemberPortrait.targets(statements)

    assert targets["work_terms"] == []
    assert targets["terms"] == ["Steam", "Hollow Knight"]

    hourly_window = ~U[2026-11-27 03:05:00Z]

    assert %{"memberTargets" => %{"terms" => ["Steam", "Hollow Knight"]}} =
             CommaWeb.MemberPortrait.with_targets(%{"appId" => "gmail"}, targets, hourly_window)

    refute Map.has_key?(
             CommaWeb.MemberPortrait.with_targets(%{"appId" => "slack"}, targets, hourly_window),
             "memberTargets"
           )
  end

  test "portrait refresh preserves prior note on truncated (final and 4-tuple assistant) or malformed model output" do
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    profile = profile |> Ecto.Changeset.change(sources: []) |> Comma.Repo.update!()

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 500,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-mini:#{workspace["id"]}",
        source_event_id: "portrait-mini:#{workspace["id"]}",
        idempotency_key: "portrait-mini:#{workspace["id"]}"
      })

    seed_note =
      "- Keep.\n\n<!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->\n- About you · duty: Prior duty · 2026-12-10\n<!-- /comma:portrait -->\n"

    {:ok, ev} =
      SalixAgent.AgentWorkspace.prepare_write(agent, "/memory/semantic/user.md", seed_note)

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "pmini:seed", %{}, [ev],
        storage_authorized: true
      )

    for reply <- [
          {:final, Jason.encode!(%{"entries" => []}), %{"stop_reason" => "length"}, %{}},
          {:assistant, Jason.encode!(%{"entries" => []}), [], %{"stop_reason" => "max_tokens"}}
        ] do
      DraftLLM.mode({:custom, fn _msgs, _opts -> reply end})

      assert {:error, :model_response_truncated} =
               perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

      assert {:ok, ^seed_note} =
               SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
    end

    DraftLLM.mode(
      {:custom, fn _msgs, _opts -> {:final, Jason.encode!(%{"entries" => [%{}]})} end}
    )

    assert {:error, :invalid_portrait} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert {:ok, ^seed_note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
  end

  test "the daily glossary adds names the owner's material shows and keeps the Router's lines" do
    {_user, workspace, _profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    for {path, body} <- [
          {"/memory/semantic/people.md", "- Heyang Zhou: colleague, everyone calls him 鹤洋\n"},
          {"/memory/semantic/glossary.md", "- 陶伟 → zanwei\n"}
        ] do
      {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent, path, body)

      {:ok, _} =
        SalixAgent.AgentActor.commit_workspace_operation(agent, "seed:" <> path, %{}, [event],
          storage_authorized: true
        )
    end

    # The write is stored in the Router's workspace, which needs credits.
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "glossary-test:#{workspace["id"]}",
        source_event_id: "glossary-test:#{workspace["id"]}",
        idempotency_key: "glossary-test:#{workspace["id"]}"
      })

    args = %{"workspace_id" => workspace["id"], "date" => "2026-11-10"}
    assert :ok = perform_job(CommaWeb.MemberGlossary, args)
    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/glossary.md")

    # The ASR gets the name; only the Router's line corrects text.
    assert "Heyang Zhou" in Salix.Bindings.MeetingGlossary.terms(note)
    assert Salix.Bindings.MeetingGlossary.parse(note) == [{"陶伟", "zanwei"}]
    refute note =~ "Invented Person"
    assert [_] = Regex.scan(~r/zanwei/, note)

    # Nothing new the next day: no model, no write.
    asked = length(DraftLLM.requests())
    SystemsClock.advance(86_400_000)
    assert :ok = perform_job(CommaWeb.MemberGlossary, %{args | "date" => "2026-11-11"})
    assert length(DraftLLM.requests()) == asked
    assert {:ok, ^note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/glossary.md")
  end

  test "portrait and glossary check storage authorization before LLM and periodic workers dedupe cancelled jobs" do
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    # Seed new glossary material so MemberGlossary would otherwise call the model.
    {:ok, people_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/people.md",
        "- Heyang Zhou: colleague\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent, "seed:people", %{}, [people_event],
        storage_authorized: true
      )

    # Revoke any bootstrap credit grants so real BillingCore storage authorization sees 0 credits.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE credit_grants SET status = 'revoked', updated_at = now() WHERE billing_account_id = $1",
      [workspace["billing_account_id"]]
    )

    asked_before = length(DraftLLM.requests())

    # Zero storage credits: both Portrait and Glossary cancel before making any LLM call.
    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             perform_job(CommaWeb.MemberGlossary, %{
               "workspace_id" => workspace["id"],
               "date" => "2026-11-10"
             })

    assert length(DraftLLM.requests()) == asked_before

    # Transient billing infrastructure error retries instead of cancelling.
    prev_storage_mod = SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod)

    on_exit(fn ->
      restore_env(:salix_agent, :storage_authorization_mod, prev_storage_mod)
    end)

    defmodule TransientStorageAuth do
      @behaviour SalixAgent.StorageAuthorization

      @impl true
      def authorize_write(_attrs),
        do: {:error, {:billing_unavailable, %{reason: "fee_control_error"}}}
    end

    SystemsRuntime.put_env(:salix_agent, :storage_authorization_mod, TransientStorageAuth)

    assert {:error, {:billing_unavailable, %{reason: "fee_control_error"}}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert length(DraftLLM.requests()) == asked_before

    # Commit-time storage authorization remains enforced if balance flips after preflight.
    start_supervised!(%{
      id: :toctou_storage_counter_agent,
      start: {Agent, :start_link, [fn -> 0 end, [name: :toctou_storage_counter_agent]]}
    })

    defmodule FlipAfterPreflightStorageAuth do
      @behaviour SalixAgent.StorageAuthorization

      @impl true
      def authorize_write(_attrs) do
        n =
          Agent.get_and_update(:toctou_storage_counter_agent, fn count -> {count, count + 1} end)

        if n == 0,
          do: :ok,
          else: {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}}
      end
    end

    SystemsRuntime.put_env(
      :salix_agent,
      :storage_authorization_mod,
      FlipAfterPreflightStorageAuth
    )

    assert {:cancel, {:billing_unavailable, %{reason: "insufficient_credits"}}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

    assert length(DraftLLM.requests()) == asked_before + 1

    assert {:error, :not_found} =
             SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")

    restore_env(:salix_agent, :storage_authorization_mod, prev_storage_mod)

    # Cancelled and discarded periodic jobs both deduplicate within their unique window
    # so 15-minute MemberSourceIngest ticks cannot re-enqueue a broken account 96x/day.
    now = SystemsClock.utc_now()

    for {worker, enqueue_fn} <- [
          {CommaWeb.MemberPortrait, fn -> CommaWeb.MemberPortrait.enqueue(profile) end},
          {CommaWeb.MemberGlossary, fn -> CommaWeb.MemberGlossary.enqueue(workspace["id"]) end},
          {CommaWeb.OpenThreads, fn -> CommaWeb.OpenThreads.enqueue(profile) end}
        ] do
      assert {:ok, %Oban.Job{id: job_id, conflict?: false}} = enqueue_fn.()

      {1, nil} =
        Comma.Repo.update_all(
          from(j in Oban.Job, where: j.id == ^job_id),
          set: [state: "cancelled", cancelled_at: now]
        )

      assert {:ok, %Oban.Job{id: ^job_id, conflict?: true}} = enqueue_fn.()

      {1, nil} =
        Comma.Repo.update_all(
          from(j in Oban.Job, where: j.id == ^job_id),
          set: [state: "discarded", discarded_at: now]
        )

      assert {:ok, %Oban.Job{id: ^job_id, conflict?: true}} = enqueue_fn.()
      assert worker.backoff(%Oban.Job{attempt: 1}) == 15 * 60
      assert worker.backoff(%Oban.Job{attempt: 2}) == 2 * 60 * 60
    end
  end

  test "periodic workers cancel permanent provider or Slack identity errors and bound snoozes" do
    {user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "periodic-retry-test:#{workspace["id"]}",
        source_event_id: "periodic-retry-test:#{workspace["id"]}",
        idempotency_key: "periodic-retry-test:#{workspace["id"]}"
      })

    {:ok, people_event} =
      SalixAgent.AgentWorkspace.prepare_write(
        agent,
        "/memory/semantic/people.md",
        "- Heyang Zhou: colleague\n"
      )

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(
        agent,
        "seed:people:retry",
        %{},
        [
          people_event
        ],
        storage_authorized: true
      )

    # Temporary rate-limit snoozes within cap, then cancels once snoozes are exhausted.
    DraftLLM.mode({:error_meta, %{"status" => 429, "retry_after_ms" => 1_800_000}})

    assert {:snooze, 1_800} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id}, attempt: 1)

    assert {:cancel, {:provider_unavailable, "rate_limited", 1_800_000}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id}, attempt: 4)

    assert {:snooze, 1_800} =
             perform_job(
               CommaWeb.MemberGlossary,
               %{"workspace_id" => workspace["id"], "date" => "2026-11-10"},
               attempt: 1
             )

    # Permanent 401 and permanent_provider_error cancel immediately without burning retries.
    DraftLLM.mode({:error_meta, %{"status" => 401}})

    assert {:cancel, {:provider_unavailable, "http_401", nil}} =
             perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id}, attempt: 1)

    DraftLLM.mode(:failed_judgment)

    assert {:cancel, {:model_error, "permanent_provider_error"}} =
             perform_job(
               CommaWeb.MemberGlossary,
               %{"workspace_id" => workspace["id"], "date" => "2026-11-10"},
               attempt: 1
             )

    # OpenThreads cancels permanent Slack identity/unsupported errors instead of retrying/discarding 96x/day.
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    {:ok, _} =
      profile
      |> Ecto.Changeset.change(
        sources: [
          %{
            "kind" => "managed_oauth",
            "appId" => "slack",
            "connectionId" => "missing-slack-connection",
            "enabled" => true
          }
        ]
      )
      |> Comma.Repo.update()

    assert {:cancel, :member_identity_unavailable} =
             perform_job(CommaWeb.OpenThreads, %{"profile_id" => profile.id}, attempt: 1)

    {:ok, _} =
      profile
      |> Ecto.Changeset.change(
        sources: [
          %{
            "kind" => "composio",
            "appId" => "slack",
            "connectionId" => "legacy-slack-connection",
            "enabled" => true
          }
        ]
      )
      |> Comma.Repo.update()

    assert {:cancel, :member_source_unsupported} =
             perform_job(CommaWeb.OpenThreads, %{"profile_id" => profile.id}, attempt: 1)
  end

  test "the daily glossary keeps the correction the owner made in a meeting Task" do
    {user, workspace, _profile, _token} = generation_fixture!()
    group = workspace["default_group_id"]
    agent = workspace["router_agent_id"]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "glossary-meeting-test:#{workspace["id"]}",
        source_event_id: "glossary-meeting-test:#{workspace["id"]}",
        idempotency_key: "glossary-meeting-test:#{workspace["id"]}"
      })

    {:ok, %{"task_id" => task}} =
      Comma.MeetingTasks.enter(user, %{}, group, %{
        "occurrence_id" => "occurrence-glossary01",
        "name" => "Standup",
        "started_at" => 1_790_000_000_000,
        "archive_date" => "2026-11-10"
      })

    # The recording instruction Comma sends under the owner's name, then the
    # owner's own reply.
    for {metadata, text} <- [
          {%{"message_type" => "meeting_recording"},
           "Process this saved meeting recording. Do not run Copilot."},
          {%{}, "赫洋 应该是 Heyang"}
        ] do
      {:ok, _} =
        SalixIM.ConversationServer.append_group_conversation_message(group, task, %{
          "actor_type" => "user",
          "user_id" => user["id"],
          "content" => text,
          "metadata" => metadata,
          "delivery_filter" => %{"participant_ids" => []}
        })
    end

    assert :ok =
             perform_job(CommaWeb.MemberGlossary, %{
               "workspace_id" => workspace["id"],
               "date" => "2026-11-10"
             })

    {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/glossary.md")
    assert Salix.Bindings.MeetingGlossary.parse(note) == [{"赫洋", "Heyang"}]
    refute note =~ "Copilot"
    refute note =~ "鹤洋"
  end

  test "the daily open threads list what the owner promised in their own Slack messages" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    # Written an hour ago: evidence older than the retention would expire.
    sent = Integer.to_string(DateTime.to_unix(SystemsClock.utc_now()) - 3600)

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      own: [
        %{
          "text" => "I'll send Milo the patrol report tomorrow",
          "user" => "UCOMMALOCAL",
          "ts" => sent <> ".000100",
          "channel" => %{"id" => "C9", "name" => "alerts"},
          "permalink" => "https://team.slack.com/archives/C9/p" <> sent <> "000100"
        }
      ],
      replies: [
        %{"user" => "UCOMMALOCAL", "ts" => sent <> ".000100", "text" => "I'll send it"},
        %{"user" => "U999", "ts" => sent <> ".000200", "text" => "Thanks, no rush"}
      ]
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    assert :ok = perform_job(CommaWeb.OpenThreads, %{"profile_id" => profile.id})

    assert [
             %{
               kind: "promised",
               status: "open",
               summary: "Send Milo the patrol report",
               counterpart: "Milo",
               thread_key: thread_key
             }
           ] = Comma.OpenThreads.list(profile.id)

    assert thread_key == "slack:C9/" <> sent <> ".000100"

    # The model reads the thread's later messages too.
    assert Enum.any?(DraftLLM.requests(), fn {messages, _tools, _opts} ->
             List.last(messages).content =~ "Thanks, no rush"
           end)

    # Turning the source off deletes its threads with its items.
    {:ok, _} =
      Recommendations.update_settings(user, %{}, workspace["id"], %{
        "autoEnableNewSources" => profile.auto_enable_new_sources,
        "schedule" => %{
          "enabled" => profile.schedule_enabled,
          "hour" => profile.schedule_hour,
          "minute" => profile.schedule_minute,
          "timezone" => profile.timezone
        },
        "sources" =>
          Enum.map(profile.sources, &%{"connectionId" => &1["connectionId"], "enabled" => false})
      })

    assert Comma.OpenThreads.list(profile.id) == []
  end

  test "an open thread that cites a merged GitHub pull request settles during tracking" do
    {user, workspace, profile, _token} = generation_fixture!()
    connect_github!(user, workspace)
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    github = Enum.find(profile.sources, &(&1["appId"] == "github"))
    slack = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [github, slack])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    member_github_http!(%{
      notifications: [],
      repos: %{
        "AFK-surf/Cue/pulls/5432" => %{
          "html_url" => "https://github.com/AFK-surf/Cue/pull/5432",
          "title" => "fix(daily-brief): keep open work",
          "state" => "closed",
          "merged" => true,
          "draft" => false
        }
      }
    })

    now = SystemsClock.utc_now()

    assert {:ok, %{open: 2}} =
             Comma.OpenThreads.record(
               profile.id,
               slack["connectionId"],
               "slack",
               [
                 %{
                   "thread_key" => "slack:C9/1761984000.000100",
                   "kind" => "promised",
                   "status" => "open",
                   "summary" => "Ship https://github.com/AFK-surf/Cue/pull/5432",
                   "quote" => "I'll merge https://github.com/AFK-surf/Cue/pull/5432",
                   "url" => "https://team.slack.com/archives/C9/p1761984000000100",
                   "evidence_at" => now,
                   "checked_ts" => "1761984000.000100"
                 },
                 %{
                   "thread_key" => "slack:C9/1761984001.000200",
                   "kind" => "promised",
                   "status" => "open",
                   "summary" =>
                     "After https://github.com/AFK-surf/Cue/pull/5432 merges, deploy staging",
                   "quote" =>
                     "I'll deploy staging right after https://github.com/AFK-surf/Cue/pull/5432 merges",
                   "url" => "https://team.slack.com/archives/C9/p1761984001000200",
                   "evidence_at" => now,
                   "checked_ts" => "1761984001.000200"
                 }
               ]
             )

    by_key = Map.new(Comma.OpenThreads.list(profile.id), &{&1.thread_key, &1.id})
    ship_id = by_key["slack:C9/1761984000.000100"]
    deploy_id = by_key["slack:C9/1761984001.000200"]

    {read_ids, %{}, closed_ids} =
      CommaWeb.OpenThreads.track(workspace, profile, slack, slack["connectionId"])

    assert Enum.sort(read_ids) == Enum.sort([ship_id, deploy_id])
    assert closed_ids == [ship_id]
  end

  test "collection feeds the item pool and hands arrivals the owner must act on to the Router" do
    disable_proactive_direct_home!()
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]
    slack = %{workspace: workspace, account: account}
    SystemsRuntime.put_env(:comma_web, :member_slack_test, slack)
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    group = workspace["default_group_id"]

    # One collection writes the pool and queues the proactive consumer when
    # items wait; the queued consumer then runs.
    collect = fn ->
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)

      if Comma.MemberSourceItems.pending?(profile.id) do
        assert_enqueued(worker: CommaWeb.ProactiveCheck, args: %{"profile_id" => profile.id})
        assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
      end
    end

    pool = fn ->
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id,
          order_by: i.url
        )
      )
    end

    router_inputs = fn ->
      {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      Enum.filter(messages, &is_map(&1["agent_input"]))
    end

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "username" => "rui",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # The first collection records the items the source already holds. Earlier
    # work stays in the Routine briefing and never interrupts the owner.
    collect.()
    assert DraftLLM.requests() == []
    assert router_inputs.() == []
    assert [%{baseline: true, attention: nil, excerpt: excerpt}] = pool.()
    assert excerpt =~ "review the plan"

    # A request without a deadline rates high. The owner personally must act, so
    # the Router receives it as evidence. Nothing has reached the owner yet.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [
        direct.("200", "<@UCOMMALOCAL> can you review the notes this week?")
      ])
    )

    collect.()
    assert [{messages, [], opts}] = DraftLLM.requests()
    assert opts["entrypoint"] == "comma_proactive"
    input = Jason.decode!(List.last(messages).content)
    assert [%{"relationship" => "direct_message_to_you"} = candidate] = input["candidates"]
    assert candidate["excerpt"] =~ "review the notes"
    # The model reads who sent the direct message.
    assert candidate["context"]["text"] =~ "sender: rui"

    assert [%{"agent_input" => %{content: text}} = message] = router_inputs.()
    assert message["metadata"]["proactive_automatic"] == true
    assert text =~ ~s("urgency":"high")
    assert text =~ "Want me to draft the reply?"
    assert text =~ "(https://team.slack.com/archives/D200/p200)"

    assert %{attention: %{"outcome" => "routed", "urgency" => "high"}} =
             Enum.find(pool.(), &(&1.url =~ "p200"))

    # Each new matter is screened in its own call, earliest due / reserve first:
    # both the reserve-eligible approval and the ordinary review route right away
    # in priority order without artificial spacing delays.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [
        direct.("400", "<@UCOMMALOCAL> please review the budget too"),
        direct.("300", "<@UCOMMALOCAL> can you approve the launch today?")
      ])
    )

    collect.()
    assert length(DraftLLM.requests()) == 3

    assert [_, %{"agent_input" => %{content: approval}}, %{"agent_input" => %{content: budget}}] =
             router_inputs.()

    assert approval =~ "approve the launch today"
    assert approval =~ ~s("decision":"interrupt")
    assert approval =~ "Comma's screening decided"
    assert budget =~ "review the budget too"

    assert %{attention: %{"outcome" => "routed", "decision" => "interrupt"}} =
             Enum.find(pool.(), &(&1.url =~ "p300"))

    assert %{attention: %{"outcome" => "routed", "decision" => "interrupt"}} =
             Enum.find(pool.(), &(&1.url =~ "p400"))

    ctx = %{
      agent_id: workspace["router_agent_id"],
      session_id: nil,
      tenant_id: workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    assert {:ok, %{"automatic_enabled" => true, "sources" => sources} = state} =
             CommaWeb.Proactive.state(%{}, ctx)

    for removed_key <-
          ~w(automatic_budget notification_budget reserve_budget code_budget prep_budget signal_budget agent_budget agent_code_budget) do
      refute Map.has_key?(state, removed_key)
    end

    key = fn text ->
      Enum.find_value(sources, &(&1["automatic"] and (&1["subject"] || "") =~ text and &1["key"]))
    end

    # Router notify records the decision idempotently across identical or retried request_ids.
    notify = %{
      "action" => "notify",
      "key" => key.("review the notes"),
      "request_id" => "decide-1"
    }

    ctx = CommaWeb.ProactiveTurn.handoff(ctx, notify["key"])

    assert {:ok, %{"decision" => %{"decision" => "notify", "decided_at" => decided_at}}} =
             CommaWeb.Proactive.act(notify, ctx)

    assert {:ok, %{"decision" => %{"decided_at" => ^decided_at}}} =
             CommaWeb.Proactive.act(notify, ctx)

    # A retry of the same decision under a new request_id is also idempotent.
    assert {:ok, %{"decision" => %{"decided_at" => ^decided_at}}} =
             CommaWeb.Proactive.act(%{notify | "request_id" => "decide-2"}, ctx)

    # Reserve notifications also succeed immediately.
    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "notify",
                 "key" => key.("approve the launch"),
                 "request_id" => "decide-3"
               },
               CommaWeb.ProactiveTurn.handoff(ctx, key.("approve the launch"))
             )

    # The Router withholds a matter only for evidence the screening did not
    # have, and says so.
    assert {:ok,
            %{
              "state" => "quiet",
              "decision" => %{
                "decision" => "quiet",
                "reason" => "Already discussed"
              }
            }} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "quiet",
                 "key" => key.("review the notes"),
                 "request_id" => "decide-4",
                 "reason" => "Already discussed"
               },
               CommaWeb.ProactiveTurn.handoff(ctx, key.("review the notes"))
             )

    # Subsequent ordinary matters route immediately without a spacing window.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :direct, [
        direct.("500", "<@UCOMMALOCAL> can you review the slides this week?"),
        direct.("400", "<@UCOMMALOCAL> please review the budget too"),
        direct.("300", "<@UCOMMALOCAL> can you approve the launch today?")
      ])
    )

    inputs = length(router_inputs.())
    requests = length(DraftLLM.requests())
    collect.()
    assert length(DraftLLM.requests()) == requests + 1
    assert length(router_inputs.()) == inputs + 1

    assert %{
             attention: %{
               "outcome" => "routed",
               "pool" => "ordinary",
               "role" => "act"
             }
           } = Enum.find(pool.(), &(&1.url =~ "p500"))

    # Already-routed items are not judged again on the next collection.
    collect.()
    assert length(DraftLLM.requests()) == requests + 1
    refute Comma.MemberSourceItems.pending?(profile.id)

    # The owner's notebook in the Router's VFS shows what Comma decided and
    # why. The server renders it from the matters and the pool; no model
    # writes it. The Workspace has no Drive device: System Files shows it.
    agent = workspace["router_agent_id"]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: "notebook-test:#{workspace["id"]}",
        source_event_id: "notebook-test:#{workspace["id"]}",
        idempotency_key: "notebook-test:#{workspace["id"]}"
      })

    # The notebook renders lazily on demand (zero ProactiveNotebook Oban jobs, zero VFS writes).
    refute_enqueued(worker: CommaWeb.ProactiveNotebook)

    assert {:ok, %{"content" => notebook}} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:error, :not_found} = SalixAgent.AgentWorkspace.entry(agent, "/Comma/Notebook.md")

    [needs_you, quiet] =
      notebook |> String.split(["## Needs you", "## Did not interrupt you"]) |> tl()

    assert needs_you =~ "approve the launch today"
    assert needs_you =~ "important"
    assert needs_you =~ "told you at"
    assert quiet =~ "review the notes"
    assert quiet =~ "stayed quiet at"
    assert quiet =~ "Already discussed"
    assert notebook =~ "Source: Slack — last read around"
    assert notebook =~ "Automatic messages are on."

    # Repeated on-demand reads are deterministic and the Router can point the owner to the notebook.
    assert {:ok, %{"hash" => hash_1}} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:ok, %{"hash" => ^hash_1}} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:ok, %{"notebook" => "/Comma/Notebook.md"}} =
             CommaWeb.Proactive.state(%{}, ctx)

    # Once another member joins, the owner's private notebook is hidden immediately.
    {:ok, member} =
      Comma.Accounts.create_user(%{
        "email" => "notebook-member-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: workspace["id"],
      user_id: member["id"],
      role: "member",
      status: "active"
    })

    assert {:error, :not_found} =
             Comma.SystemFiles.read(user, %{}, group, "/Comma/Notebook.md")

    assert {:ok, %{"notebook" => nil}} = CommaWeb.Proactive.state(%{}, ctx)

    # The scheduled Routine reads the same pool. Collection ran within its
    # interval, so the run makes no provider read and offers the pooled items.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(slack, :reads, SystemsRuntime.Proc.self())
    )

    assert :ok = RecommendationRuntime.reconcile_profile(profile.id)
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id)

    {:ok, %{run: run}} =
      Recommendations.begin_schedule_occurrence(profile.id, profile.schedule_id, 1_789_738_000)

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    refute_received {:slack_read, _path}
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    {messages, [], %{"entrypoint" => "comma_recommendation"}} = List.last(DraftLLM.requests())

    # Publishing a scheduled briefing updates the Routine projection silently:
    # it does not hand over to the Router or create a Home briefing matter.
    briefing_key = SalixIM.MailInteraction.key("routine", "briefing")

    assert Enum.filter(router_inputs.(), &(&1["metadata"]["mail_source"] == briefing_key)) == []

    {:ok, _, _home_ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)
    {:ok, conversation} = SalixIM.Conversations.get_group_conversation_record(group, home)
    refute Map.has_key?(SalixIM.MailInteraction.entries(conversation), briefing_key)

    assert Jason.decode!(List.last(messages).content)["candidates"]
           |> Enum.map(& &1["url"])
           |> Enum.sort() ==
             Enum.sort(
               Enum.map(pool.(), & &1.url) -- ["https://team.slack.com/archives/D200/p200"]
             )

    # Every collection schedules the next one; repeated runs keep one waiting job.
    assert [%{state: "scheduled"}] =
             Enum.filter(
               Comma.Repo.all(Oban.Job),
               &(&1.worker == "CommaWeb.MemberSourceIngest" and &1.state != "completed")
             )
  end

  test "mail that the next collection no longer returns never reaches the owner" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("300")])
    assert f.pending.() == ["https://team.slack.com/archives/D300/p300"]

    # The owner answered before the check: the next collection no longer
    # returns the request, so nothing is judged or sent.
    f.collect.([])
    assert :ok = f.check.()
    assert DraftLLM.requests() == []
    assert f.router_inputs.() == []
  end

  test "a source turned off loses its waiting items at once" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("400")])
    assert f.pending.() == ["https://team.slack.com/archives/D400/p400"]

    {:ok, _} =
      Recommendations.update_settings(f.user, %{}, f.workspace["id"], f.settings.(false))

    assert Comma.Repo.aggregate(Comma.Data.MemberSourceItem, :count) == 0
    assert :ok = f.check.()
    assert DraftLLM.requests() == []
    assert f.router_inputs.() == []
  end

  test "a provider read started before source disable cannot restore its items" do
    f = withdrawal_fixture!()
    state = SystemsRuntime.fetch_env!(:comma_web, :member_slack_test)

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.merge(state, %{hold: SystemsRuntime.Proc.self(), direct: [f.approval.("450")]})
    )

    collecting =
      SystemsRuntime.Task.async(fn ->
        CommaWeb.MemberSourceIngest.ingest(f.workspace, f.user["id"])
      end)

    settle_receive({:source_waiting, reader})
    {:ok, _} = Recommendations.update_settings(f.user, %{}, f.workspace["id"], f.settings.(false))
    SystemsRuntime.Proc.send(reader, :continue)
    assert {:ok, %{new: 0, changed: 0}} = settled_await(collecting)
    assert Comma.Repo.aggregate(Comma.Data.MemberSourceItem, :count) == 0
    assert Comma.Repo.aggregate(Comma.Data.MemberSourceState, :count) == 0
    assert :ok = f.check.()
    assert DraftLLM.requests() == []
    assert f.router_inputs.() == []
  end

  test "a reminder in another thread continues the earlier matter the owner was told about" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("470")])
    assert :ok = f.check.()
    assert [_first] = f.router_inputs.()

    reminder =
      f.approval.("480")
      |> Map.put("text", "Reminder: <@UCOMMALOCAL> can you approve the launch today?")

    f.collect.([reminder])
    assert :ok = f.check.()
    assert [_first, %{"agent_input" => %{content: handoff}}] = f.router_inputs.()

    # The Router sees the earlier matter with the handoff.
    assert handoff =~ ~s("continues")
    assert handoff =~ "approve the launch"

    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.workspace["default_group_id"])

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(
        f.workspace["default_group_id"],
        home["conversation_id"]
      )

    [later] =
      for {_key, value} <- SalixIM.MailInteraction.entries(conversation),
          value["source_url"] =~ "p480",
          do: value

    assert later["continues"]["subject"] =~ "approve the launch"
    assert later["assessment"]["cost"] != nil

    # The notebook shows the two together.
    notebook =
      CommaWeb.ProactiveNotebook.render(%{
        now: SystemsClock.system_time(:millisecond),
        locale: "en",
        timezone: "Etc/UTC",
        automatic: true,
        notifications: {:open, 5},
        urgent: {:open, 5},
        matters: Map.values(SalixIM.MailInteraction.entries(conversation)),
        monitors: [],
        sources: [],
        judged: [],
        briefing: nil,
        portrait: []
      })

    assert notebook =~ "continues: "
  end

  test "the screening reads the owner's notebook with each candidate" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    lunch = f.approval.("460") |> Map.put("text", "Lunch menu for Friday")
    f.collect.([lunch, f.approval.("470")])
    assert :ok = f.check.()

    # The Router stays quiet about the approval.
    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(group, home["conversation_id"])

    [key] = Map.keys(SalixIM.MailInteraction.entries(conversation))

    router_ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => f.user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{"action" => "quiet", "key" => key, "request_id" => "quiet-470"},
               CommaWeb.ProactiveTurn.handoff(router_ctx, key)
             )

    assert {:ok, %{"content" => stored}} =
             Comma.SystemFiles.read(f.user, %{}, group, "/Comma/Notebook.md")

    assert [_, quiet] = String.split(stored, "## Did not interrupt you")
    assert quiet =~ "approve the launch"

    f.collect.([
      f.approval.("480") |> Map.put("text", "<@UCOMMALOCAL> the launch notes are ready")
    ])

    assert :ok = f.check.()

    {messages, _tools, _meta} = List.last(DraftLLM.requests())

    payload =
      messages
      |> Enum.filter(&(&1.role == "user"))
      |> Enum.reduce(%{}, fn %{content: content}, acc ->
        Map.merge(acc, Jason.decode!(content))
      end)

    notebook = payload["notebook"]

    # What comes up is there; what Comma did not interrupt the owner about is not.
    assert notebook =~ "Lunch menu"
    refute notebook =~ "Did not interrupt you"
    refute notebook =~ "approve the launch"

    # Once another member joins, the screening leaves the owner's notebook out immediately.
    {:ok, member} =
      Comma.Accounts.create_user(%{
        "email" => "notebook-reader-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    Comma.Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: f.workspace["id"],
      user_id: member["id"],
      role: "member",
      status: "active"
    })

    requests = length(DraftLLM.requests())

    f.collect.([
      f.approval.("490") |> Map.put("text", "<@UCOMMALOCAL> the launch slides are ready")
    ])

    assert :ok = f.check.()

    assert {:error, :not_found} =
             Comma.SystemFiles.read(f.user, %{}, group, "/Comma/Notebook.md")

    assert [{messages, _tools, _meta}] = Enum.drop(DraftLLM.requests(), requests)

    multi_payload =
      messages
      |> Enum.filter(&(&1.role == "user"))
      |> Enum.reduce(%{}, fn %{content: content}, acc ->
        Map.merge(acc, Jason.decode!(content))
      end)

    refute Map.has_key?(multi_payload, "notebook")
    refute Enum.any?(messages, &String.contains?(&1.content, "Lunch menu"))
    refute Enum.any?(messages, &String.contains?(&1.content, ~s("notebook":)))
  end

  @tag :slice2_r1
  test "a newer muted Slack mention cannot bury the urgent mention of the same pull request" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    {:ok, _, ctx, _} = CommaWeb.HomeMail.context(f.user, %{}, group)

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "scope_rule",
                 "scope_mode" => "muted",
                 "key" => "slack_channel:C0BEVT4QPM1",
                 "request_id" => "mute"
               },
               ctx
             )

    rows =
      for {channel, ts} <- [
            {"C0BEVT4QPM1", "1795000012000100"},
            {"C0BEVT4QPB1", "1795000011000100"}
          ] do
        %{
          "item_key" => ts,
          "toolkit" => "slack",
          "app" => "Slack",
          "relationship" => "mentioned_you",
          "title" => "Approve the launch today",
          "excerpt" =>
            "<@UCOMMALOCAL> can you approve the launch today? https://github.com/example/repo/pull/42",
          "facts" => %{"channelName" => "review", "ts" => ts},
          "url" => "https://team.slack.com/archives/#{channel}/p#{ts}"
        }
      end

    assert {:ok, _} =
             Comma.MemberSourceItems.record(
               profile_id(f),
               %{
                 collected: %{
                   f.account => %{"toolkit" => "slack", "app" => "Slack", "items" => rows}
                 }
               },
               [f.account],
               DateTime.add(SystemsClock.utc_now(), 1, :second)
             )

    records = Comma.MemberSourceItems.pending(profile_id(f), 24)
    assert length(records) == 2

    assert [%{"members" => [_, _]}] =
             records
             |> Enum.map(&CommaWeb.ProactiveCheck.view/1)
             |> CommaWeb.ProactiveMatters.group()

    a = Enum.find(records, &(&1.url == hd(rows)["url"]))
    b = Enum.find(records, &(&1.id != a.id))
    now = SystemsClock.system_time(:millisecond)
    due = now + 3_600_000

    Comma.Repo.update!(
      Ecto.Changeset.change(a,
        attention: %{
          "outcome" => "deferred",
          "at" => now - 1000,
          "next_at" => now - 1,
          "due_at" => due
        }
      )
    )

    assert :ok = f.check.()

    assert %{"outcome" => "quiet", "due_at" => ^due, "assessment" => %{"scope_muted" => true}} =
             Comma.Repo.reload!(a).attention

    assert Comma.Repo.reload!(b).attention["outcome"] == "routed"
    assert [%{"agent_input" => %{content: content}}] = f.router_inputs.()
    assert content =~ b.url
    refute content =~ a.url
  end

  test "consecutive ordinary handoffs are uncapped while role/link filtering, no-auto-delegation, duplicate suppression, and continues chains stay enforced" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    owner = f.user["id"]
    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)

    router_ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => owner,
           "source_actor_type" => "user"
         }, nil}
    }

    # Send 10 back-to-back ordinary notifications (> former 8/day cap and 0 spacing): all succeed.
    for i <- 1..10 do
      key = SalixIM.MailInteraction.key("internal", "earlier-#{i}")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "pool" => "ordinary",
                 "key" => key,
                 "request_id" => "earlier-#{i}",
                 "account_id" => "internal",
                 "thread_id" => "earlier-#{i}",
                 "message_id" => "m#{i}",
                 "subject" => "Earlier notice #{i}",
                 "text" => "Earlier notice #{i}"
               })

      assert {:ok, _} =
               CommaWeb.Proactive.act(
                 %{"action" => "notify", "key" => key, "request_id" => "decide-#{i}"},
                 CommaWeb.ProactiveTurn.handoff(router_ctx, key)
               )
    end

    inputs = length(f.router_inputs.())
    requests = length(DraftLLM.requests())

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # New arrivals: an approval due today (reserve), another person's pull request
    # (subscribed -> quiet), the owner's own request someone else took up (waiting),
    # and an ordinary review without a deadline (routes immediately after reserve).
    f.collect.([
      f.approval.("610"),
      direct.("620", "FYI the teammate's pull request #12 failed CI, review needed"),
      direct.("630", "<@UCOMMALOCAL> your pull request: Ana is reviewing it now"),
      direct.("640", "<@UCOMMALOCAL> can you review the notes this week?")
    ])

    assert :ok = f.check.()

    assert length(DraftLLM.requests()) == requests + 4

    assert [
             %{"agent_input" => %{content: handoff, trusted_origin: origin}},
             %{"agent_input" => %{content: ordinary_handoff}}
           ] = Enum.drop(f.router_inputs.(), inputs)

    assert handoff =~ "approve the launch"
    assert handoff =~ ~s("pool":"reserve")
    # The handoff is evidence, not delegated work.
    assert origin["proactive_handoff"] == true
    assert ordinary_handoff =~ "review the notes"
    assert ordinary_handoff =~ ~s("pool":"ordinary")

    attention = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%p#{ts}")
        )
      ).attention
    end

    assert %{"outcome" => "routed", "pool" => "reserve", "role" => "act"} = attention.("610")
    assert %{"outcome" => "waiting", "role" => "waiting"} = attention.("630")
    assert %{"outcome" => "routed", "pool" => "ordinary", "role" => "act"} = attention.("640")

    assert %{"outcome" => "quiet", "assessment" => %{"link" => "subscribed"}} =
             attention.("620")

    key =
      Enum.find_value(
        elem(CommaWeb.Proactive.state(%{}, router_ctx), 1)["sources"],
        &((&1["source_url"] || "") =~ "p610" and &1["key"])
      )

    # In the turn of that handoff alone the Router cannot start work in a
    # Task; it offers the step and the owner's answer starts it.
    assert {:error, :proactive_handoff_not_delegation} =
             CommaWeb.Proactive.act(
               %{"action" => "draft", "key" => key, "request_id" => "draft-urgent"},
               %{router_ctx | acting: {:person, origin, nil}}
             )

    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             CommaWeb.Proactive.act(
               %{"action" => "notify", "key" => key, "request_id" => "decide-urgent"},
               CommaWeb.ProactiveTurn.handoff(router_ctx, key)
             )

    # Already-settled items do not re-trigger on a subsequent check.
    assert :ok = f.check.()
    assert length(Enum.drop(f.router_inputs.(), inputs)) == 2
    refute Comma.MemberSourceItems.pending?(profile_id(f))

    # The owner handled the approval. A reminder about it brings no new cost
    # or deadline: it does not revive the matter or route again.
    SystemsClock.advance(1_000)

    {:ok, latest} = SalixIM.Conversations.get_group_conversation_record(group, home)
    url = SalixIM.MailInteraction.entries(latest)[key]["source_url"]

    assert {:ok, %{"state" => "handled"}} =
             CommaWeb.Proactive.act(
               %{"action" => "handled", "key" => key, "request_id" => "done-urgent"},
               CommaWeb.ProactiveTurn.owner(ctx, owner, url <> " done")
             )

    reminder =
      f.approval.("650")
      |> Map.put("text", "Reminder: <@UCOMMALOCAL> can you approve the launch today?")

    f.collect.([reminder])
    assert :ok = f.check.()
    assert length(Enum.drop(f.router_inputs.(), inputs)) == 2
    assert %{"outcome" => "duplicate", "of" => ^key} = attention.("650")

    # A later step the judgment does not call a copy is a new event of the
    # chain: it reaches the Router with the handled matter it continues, and
    # the Router weighs what the owner already decided.
    SystemsClock.advance(1_000)

    f.collect.([
      f.approval.("655")
      |> Map.put("text", "Following up: <@UCOMMALOCAL> can you approve the launch today?")
    ])

    assert :ok = f.check.()

    assert [_urgent, _notes, %{"agent_input" => %{content: later}}] =
             Enum.drop(f.router_inputs.(), inputs)

    assert later =~ ~s("continues":{)
    assert %{"outcome" => "routed"} = attention.("655")

    # A new step after the owner handled it, such as a moved deadline, is not
    # a copy: it reaches the Router.
    SystemsClock.advance(1_000)

    moved =
      f.approval.("660")
      |> Map.put(
        "text",
        "<@UCOMMALOCAL> the launch moved: can you approve the launch by " <>
          (SystemsClock.utc_now()
           |> DateTime.add(1, :hour)
           |> DateTime.truncate(:second)
           |> DateTime.to_iso8601()) <> "?"
      )

    f.collect.([moved])
    assert :ok = f.check.()
    assert length(Enum.drop(f.router_inputs.(), inputs)) == 4
    assert %{"outcome" => "routed", "pool" => "reserve"} = attention.("660")

    assert {:ok, %{"waiting" => [%{"url" => waiting_url}]}} =
             CommaWeb.Proactive.state(%{}, router_ctx)

    assert waiting_url =~ "p630"

    # Concurrent handoffs serialize cleanly in ConversationActor and all admit without caps.
    attempts =
      for i <- 1..6 do
        Task.async(fn ->
          SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
            "action" => "present",
            "automatic" => true,
            "urgency" => "critical",
            "pool" => "reserve",
            "assessment" => %{
              "role" => "act",
              "cost" => "The account stays exposed",
              "due" => DateTime.to_iso8601(SystemsClock.utc_now()),
              "reversible" => false
            },
            "key" => SalixIM.MailInteraction.key("internal", "race-#{i}"),
            "request_id" => "race-#{i}",
            "account_id" => "internal",
            "thread_id" => "race-#{i}",
            "message_id" => "m1",
            "subject" => "Race #{i}",
            "text" => "Race #{i}"
          })
        end)
      end

    results = Enum.map(attempts, &SystemsClock.Test.settled_await/1)
    assert Enum.count(results, &match?({:ok, _}, &1)) == 6
  end

  test "a fresh verification code projects directly into Home with a no_wake context note after heavy ordinary traffic" do
    f = withdrawal_fixture!()
    group = f.workspace["default_group_id"]
    owner = f.user["id"]
    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, group)

    router_ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => owner,
           "source_actor_type" => "user"
         }, nil}
    }

    for i <- 1..10 do
      key = SalixIM.MailInteraction.key("internal", "earlier-#{i}")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "pool" => "ordinary",
                 "key" => key,
                 "request_id" => "earlier-#{i}",
                 "account_id" => "internal",
                 "thread_id" => "earlier-#{i}",
                 "message_id" => "m#{i}",
                 "subject" => "Earlier notice #{i}",
                 "text" => "Earlier notice #{i}"
               })

      assert {:ok, _} =
               CommaWeb.Proactive.act(
                 %{"action" => "quiet", "key" => key, "request_id" => "quiet-earlier-#{i}"},
                 CommaWeb.ProactiveTurn.handoff(router_ctx, key)
               )
    end

    inputs = length(f.router_inputs.())

    f.collect.([
      %{
        "text" => "<@UCOMMALOCAL> your verification code is 482913, valid for 10 minutes",
        "user" => "U777",
        "ts" => "810",
        "channel" => %{"id" => "D810", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D810/p810"
      }
    ])

    assert :ok = f.check.()

    # Fresh verification codes project directly into Home with a no_wake Router context note.
    assert {:ok, messages} =
             SalixIM.Conversations.list_group_conversation_messages(group, home)

    assert [%{"agent_input" => %{no_wake: true, content: ctx_json}}] =
             messages |> Enum.filter(&is_map(&1["agent_input"])) |> Enum.drop(inputs)

    assert %{"event" => "proactive_code_notified", "pool" => "code"} = Jason.decode!(ctx_json)

    assert Enum.any?(messages, fn msg ->
             msg["kind"] == "message" and msg["actor_type"] == "agent" and
               Enum.any?(msg["content"] || [], fn b ->
                 b["type"] == "text" and String.contains?(b["text"] || "", "482913")
               end)
           end)

    attention =
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, "%p810")
        )
      ).attention

    assert %{"outcome" => "routed", "pool" => "code", "assessment" => %{"code" => true}} =
             attention
  end

  test "night quiet hours defer ordinary arrivals until 09:00 local and calendar items still wake at due_at" do
    f = withdrawal_fixture!()
    profile = Comma.Repo.get!(Comma.Data.RecommendationProfile, profile_id(f))
    hour = 60 * 60 * 1000

    # Set owner timezone to Asia/Shanghai and advance virtual clock to 23:00 Asia/Shanghai (15:00 UTC).
    Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: "Asia/Shanghai"))
    now = SystemsClock.utc_now()
    shanghai_hour = rem(now.hour + 8, 24)

    advance_hours =
      if shanghai_hour >= 22 or shanghai_hour < 8 do
        0
      else
        23 - shanghai_hour
      end

    if advance_hours > 0, do: SystemsClock.advance(advance_hours * hour)

    due = SystemsClock.utc_now() |> DateTime.add(25, :hour) |> DateTime.truncate(:second)

    approval =
      f.approval.("710")
      |> Map.put(
        "text",
        "<@UCOMMALOCAL> can you approve the launch by #{DateTime.to_iso8601(due)}?"
      )

    f.collect.([approval])
    assert :ok = f.check.()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    attention = fn -> attention_of.("p710") end

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    assert %{
             "outcome" => "deferred",
             "reason" => "quiet_hours",
             "next_at" => next_at
           } = att = attention.()

    refute Map.has_key?(att, "rechecks")

    assert next_at > SystemsClock.system_time(:millisecond)
    refute Comma.MemberSourceItems.pending?(profile_id(f))

    # At 09:00 local, quiet hours end and the deferred matter wakes and routes immediately.
    SystemsClock.advance(next_at - SystemsClock.system_time(:millisecond))
    assert Comma.MemberSourceItems.pending?(profile_id(f))
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention.()

    # An accepted meeting a week ahead is the calendar's: nothing reaches the
    # Router, but it is looked at again as the day comes near, and then it
    # is the owner's move.
    meeting_at = SystemsClock.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

    f.collect.([
      direct.("720", "Invitation: all-hands by #{DateTime.to_iso8601(meeting_at)}")
    ])

    assert :ok = f.check.()
    meeting = fn -> attention_of.("p720") end
    near = DateTime.to_unix(meeting_at, :millisecond) - 72 * hour
    assert %{"outcome" => "quiet", "role" => "calendar", "due_at" => ^near} = meeting.()

    SystemsClock.advance(near - SystemsClock.system_time(:millisecond))

    f.collect.([
      direct.("720", "Invitation: all-hands by #{DateTime.to_iso8601(meeting_at)}"),
      direct.("721", "Invitation: all-hands by #{DateTime.to_iso8601(meeting_at)} starts soon")
    ])

    assert Comma.MemberSourceItems.pending?(profile_id(f))
    assert :ok = f.check.()
    assert %{"outcome" => "routed", "role" => "act"} = attention_of.("p721")
    # The first notice was screened again as it woke, with its own full
    # assessment: its reserve window has opened, so it waits for the day.
    meeting_ms = DateTime.to_unix(meeting_at, :millisecond)
    assert %{"outcome" => "quiet", "due_at" => ^meeting_ms} = meeting.()
  end

  test "a handed-over matter whose links the screening did not read says so" do
    f = withdrawal_fixture!()

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # Seventeen reserve-eligible requests, the first a second older: the
    # screening reads the links of the newest sixteen, and the check hands over
    # the oldest three first without spacing contention.
    requests = for n <- 901..917, do: direct.("#{n}", "can you approve the launch today (#{n})?")
    f.collect.(Enum.take(requests, 1))
    SystemsClock.advance(1_000)
    f.collect.(requests)
    assert :ok = f.check.()

    assert [first, second, third] =
             Enum.map(f.router_inputs.(), fn %{"agent_input" => %{content: text}} ->
               [_, json] = String.split(text, "\n", parts: 2)
               Jason.decode!(json)
             end)

    # The oldest was not read before the screening: its handoff carries the
    # read as evidence the screening did not have.
    assert first["url"] =~ "p901"
    assert first["linked"] == nil
    assert first["linked_after_screening"] == []

    for later <- [second, third] do
      assert later["linked"] == []
      assert later["linked_after_screening"] == nil
    end
  end
end
