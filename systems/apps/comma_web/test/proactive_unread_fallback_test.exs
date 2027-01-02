defmodule CommaWeb.ProactiveUnreadFallbackTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, Repo, RouterNotifications, TelegramLinks}
  alias CommaWeb.{HomeMail, Proactive, ProactiveUnreadFallback}

  alias SalixIM.{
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
                "id" => 900,
                "is_bot" => true,
                "first_name" => "Comma",
                "username" => "comma_product_bot"
              }
            })
          )

        {"POST", ["bot" <> _token, "sendMessage"]} ->
          {:ok, raw, conn} = read_body(conn)

          SystemsRuntime.Proc.send(
            SystemsRuntime.fetch_env!(:comma_web, :unread_fallback_test_pid),
            {:telegram_sent, Jason.decode!(raw)}
          )

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ok" => true, "result" => %{"message_id" => 77}}))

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
            {:comma_web, :unread_fallback_test_pid}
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

    SystemsRuntime.put_env(:comma_web, :unread_fallback_test_pid, SystemsRuntime.Proc.self())

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "fallback-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user, %{"name" => "Fallback Test"})
    {:ok, desktop_session} = Accounts.create_session(user["id"], client_kind: "electron")
    assert :ok = Accounts.Sessions.touch_active(desktop_session)

    {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
    connect_id = bind_telegram!(workspace, user["id"], "42001")

    %{
      user: user,
      session: desktop_session,
      workspace: workspace,
      ctx: ctx,
      home: home,
      connect_id: connect_id
    }
  end

  @tag :slice2_r1
  test "muting after the automatic handoff blocks its notify", c do
    {key, entry, ctx, guard, mute} = notify_guard(c)
    assert {:ok, _} = mute.()
    assert_raise RuntimeError, ~r/proactive_disabled/, guard

    assert {:error, :proactive_disabled} =
             Proactive.act(
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => entry["generation"],
                 "request_id" => "notify"
               },
               ctx
             )

    assert fallback_jobs() == []
  end

  @tag :slice2_r2
  test "the same implicit notify receipt cannot authorize a visible retry after mute", c do
    {key, _, _, guard, mute} = notify_guard(c)
    assert :ok = guard.()
    {:ok, before} = SalixIM.Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
    receipt = MailInteraction.entries(before)[key]
    assert receipt["decision"]["decision"] == "notify"
    assert {:ok, _} = mute.()
    assert_raise RuntimeError, ~r/proactive_disabled/, guard

    {:ok, after_mute} =
      SalixIM.Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

    assert MailInteraction.entries(after_mute)[key] == receipt
  end

  @tag :slice2_r3
  test "clearing a mute cannot replay an implicit notify already committed before mute", c do
    {_, _, _, guard, mute} = notify_guard(c)
    assert :ok = guard.()
    assert {:ok, _} = mute.()
    SystemsClock.advance(1)

    assert {:ok, _} =
             Proactive.act(
               %{
                 "action" => "scope_rule",
                 "key" => "github_repo:org/review",
                 "scope_mode" => "clear",
                 "request_id" => "clear"
               },
               c.ctx
             )

    assert_raise RuntimeError, ~r/proactive_disabled/, guard
  end

  @tag :slice2_r3
  test "disabling automatic reminders blocks a committed implicit notify retry", c do
    {_, _, _, guard, _} = notify_guard(c)
    assert :ok = guard.()

    assert {:ok, %{"enabled" => false}} =
             Proactive.configure(c.user, %{}, c.ctx.group_id, %{
               "enabled" => false,
               "request_id" => "off"
             })

    assert_raise RuntimeError, ~r/proactive_disabled/, guard
  end

  defp notify_guard(c) do
    group = c.ctx.group_id
    key = MailInteraction.key("work", "approval")

    assert {:ok, entry} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], c.ctx.agent_id, %{
               "action" => "present",
               "automatic" => true,
               "account_id" => "work",
               "key" => key,
               "thread_id" => "approval",
               "message_id" => "a",
               "subject" => "Approval",
               "text" => "Approval",
               "request_id" => "hand",
               "source_url" => "https://github.com/org/review/pull/9"
             })

    ctx = CommaWeb.ProactiveTurn.handoff(c.ctx, key)

    mute = fn ->
      Proactive.act(
        %{
          "action" => "scope_rule",
          "key" => "github_repo:org/review",
          "scope_mode" => "muted",
          "request_id" => "mute"
        },
        c.ctx
      )
    end

    terminal =
      Map.merge(ctx, %{
        proactive_implicit_notify: %{
          key: key,
          generation: entry["generation"],
          conversation_id: c.home
        },
        terminal_decision_outcome: "done",
        terminal_reply_binding: %{"kind" => "internal_system"},
        tool_call_id: "implicit"
      })

    guard = fn ->
      SalixAgent.ProactiveHandoffGuard.commit_before_terminal_reply!(
        "im_api.internal.send_message",
        %{"conversation_id" => c.home, "connect_id" => "internal"},
        terminal
      )
    end

    {key, entry, ctx, guard, mute}
  end

  @tag :slice2_r1
  test "link_task after two clears cannot revive an old fallback", c do
    {key, _, entry} =
      present_and_notify!(c, "old-link", url: "https://github.com/org/review/pull/9")

    [job] = fallback_jobs()
    append_router_reply!(c, "old notice")

    for i <- 1..2, mode <- ~w(muted clear) do
      SystemsClock.advance(1)

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "scope_rule",
                   "key" => "github_repo:org/review",
                   "scope_mode" => mode,
                   "request_id" => "#{mode}-#{i}"
                 },
                 c.ctx
               )
    end

    SystemsClock.advance(1)

    assert {:ok, _} =
             ConversationServer.mail_interaction(
               c.ctx.group_id,
               c.home,
               c.user["id"],
               c.ctx.agent_id,
               %{
                 "action" => "link_task",
                 "key" => key,
                 "generation" => entry["generation"],
                 "request_id" => "link",
                 "task_id" => "tsk_link"
               }
             )

    legacy = %{
      job
      | args: Map.delete(job.args, "queued_at_ms"),
        inserted_at: DateTime.from_unix!(job.args["queued_at_ms"], :millisecond)
    }

    assert :ok = ProactiveUnreadFallback.perform(legacy)
    assert :ok = ProactiveUnreadFallback.perform(job)
    settle()
    refute_received {:telegram_sent, _}
    present_and_notify!(c, "new-link", url: "https://github.com/org/review/pull/10")
    [_, fresh] = fallback_jobs()
    append_router_reply!(c, "new notice")
    assert :ok = ProactiveUnreadFallback.perform(fresh)
    settle_receive({:telegram_sent, %{"text" => "new notice"}})
  end

  for mode <- ~w(muted brief_only) do
    @tag :boundary
    test "a new #{mode} rule stops queued unread fallback but not a different repo", c do
      present_and_notify!(c, "scope", url: "https://github.com/org/review/pull/9")
      [job] = fallback_jobs()
      append_router_reply!(c, "Approve the release now.")

      for repo <- ~w(review other) do
        assert {:ok, _} =
                 Proactive.act(
                   %{
                     "action" => "scope_rule",
                     "key" => "github_repo:org/" <> repo,
                     "scope_mode" => unquote(mode),
                     "request_id" => "scope-" <> repo
                   },
                   c.ctx
                 )
      end

      assert :ok = ProactiveUnreadFallback.perform(job)
      settle()
      refute_received {:telegram_sent, _}

      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "scope_rule",
                   "key" => "github_repo:org/review",
                   "scope_mode" => "clear",
                   "request_id" => "clear"
                 },
                 c.ctx
               )

      assert :ok = ProactiveUnreadFallback.perform(job)
      settle()
      refute_received {:telegram_sent, _}
      SystemsClock.advance(1)
      present_and_notify!(c, "fresh", url: "https://github.com/org/review/pull/10")
      [_, fresh] = fallback_jobs()
      append_router_reply!(c, "New escalation")
      assert :ok = ProactiveUnreadFallback.perform(fresh)
      settle_receive({:telegram_sent, %{"text" => "New escalation"}})
    end
  end

  @tag :boundary
  test "closure notices recheck scope after queueing even when only the URL remains", c do
    group = c.workspace["default_group_id"]

    args = %{
      "group_id" => group,
      "workspace_id" => c.workspace["id"],
      "home_id" => c.home,
      "owner_id" => c.user["id"],
      "router_agent_id" => c.ctx.agent_id,
      "key" => "evicted",
      "url" => "https://github.com/org/review/pull/9",
      "subject" => "Review"
    }

    worker = CommaWeb.ProactiveDeferredDelivery

    {:ok, old} =
      worker.enqueue_close_advice(
        Map.put(args, "obs", "old"),
        SystemsClock.system_time(:millisecond) + 3_600_000
      )

    SystemsClock.advance(1)

    for mode <- ~w(muted brief_only clear) do
      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "scope_rule",
                   "key" => "github_repo:org/review",
                   "scope_mode" => mode,
                   "request_id" => "scope-#{mode}"
                 },
                 c.ctx
               )

      assert :ok = worker.perform(old)
      SystemsClock.advance(1)
      assert :ok = worker.deliver_close_advice(Map.put(args, "obs", mode))

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)

      assert Enum.count(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "proactive_close_advice")
             ) == if(mode == "clear", do: 1, else: 0)
    end
  end

  test "unread automatic reminder delivers exact Router text after 3 minutes without duplicating Home",
       c do
    assert Accounts.present?(c.user["id"])
    assert [_ | _] = CommaWeb.ProactiveDelivery.personal_targets(c.workspace, c.user["id"])
    {key, notify_req, notified} = present_and_notify!(c, "slack-mention-1")
    assert ProactiveUnreadFallback.eligible?(notified)

    # One delayed fallback job is scheduled ~3 minutes out.
    assert [job] = fallback_jobs()
    assert job.args["key"] == key
    assert job.args["notify_request_id"] == notify_req
    diff = DateTime.diff(job.scheduled_at, job.inserted_at, :second)
    assert diff in 175..185

    # The Router then posts its visible reminder in Home.
    reminder_text = "Sam @mentioned you in #design asking for your sign-off on the launch plan."
    reminder = append_router_reply!(c, reminder_text)

    # Even if a later badge poll reconciles RouterNotifications, read_seq stays
    # before the reminder because notify initialized the baseline beforehand.
    assert {:ok, _} = RouterNotifications.reconcile(c.workspace, continue?: false)
    assert RouterNotifications.read_seq(c.workspace["id"]) < reminder["seq"]

    assert :ok = ProactiveUnreadFallback.perform(job)

    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => sent_text}})
    assert sent_text == reminder_text

    # PlatformMessage.personal_copy? suppresses a duplicate provider.message in Home.
    settle()

    {:ok, messages} =
      Conversations.list_group_conversation_messages(c.workspace["default_group_id"], c.home)

    refute Enum.any?(messages, &(get_in(&1, ["metadata", "event_type"]) == "provider.message"))
  end

  test "still delivers fallback when Router posts Home reminder before calling proactive.act notify",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key = MailInteraction.key("slack", "out-of-order-1")

    assert {:ok, presented} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{
                 "role" => "act",
                 "cost" => "Teammate waiting now",
                 "reversible" => false,
                 "code" => false,
                 "signal" => false
               },
               "key" => key,
               "request_id" => "present-out-of-order-1",
               "text" => "Background handoff",
               "subject" => "Out-of-order notify",
               "account_id" => "slack",
               "thread_id" => "out-of-order-1",
               "message_id" => "v1",
               "source_url" => ""
             })

    # Router posts its visible Home message BEFORE calling proactive.act(notify)
    # (for example, when ProactiveHandoffGuard refuses end_turn).
    reminder_text = "Alex asked in #infra whether we can cut the hotfix now."
    _reminder = append_router_reply!(c, reminder_text)

    assert {:ok, _notified} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key,
               "generation" => presented["generation"],
               "request_id" => "notify-out-of-order-1",
               "reason" => "Action needed now"
             })

    assert [job] = fallback_jobs()
    assert :ok = ProactiveUnreadFallback.perform(job)

    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => sent_text}})
    assert sent_text == reminder_text
  end

  test "skips fallback when the owner read past the reminder via RouterNotifications.read", c do
    {_key, _notify_req, _} = present_and_notify!(c, "read-check-1")
    [job] = fallback_jobs()

    reminder = append_router_reply!(c, "Sam asked whether to ship v2 today.")

    assert {:ok, _} =
             RouterNotifications.read(
               c.user,
               c.session,
               c.workspace["default_group_id"],
               reminder["message_id"]
             )

    assert :ok = ProactiveUnreadFallback.perform(job)
    settle_refute_receive({:telegram_sent, _})
  end

  test "skips fallback when the owner replies in Home or via personal IM after notify", c do
    {_key, _notify_req, _} = present_and_notify!(c, "reply-check-1")
    [job] = fallback_jobs()

    _reminder = append_router_reply!(c, "Review PR #418 before release?")

    assert {:ok, _} =
             RouterConversationInput.append_user_message(c.workspace["default_group_id"], %{
               "content" => "On it now"
             })

    assert :ok = ProactiveUnreadFallback.perform(job)
    settle_refute_receive({:telegram_sent, _})

    # Inbound personal IM reply also suppresses fallback.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
    {_key2, _notify_req2, _} = present_and_notify!(c, "reply-check-2")
    [job2] = fallback_jobs()
    _reminder2 = append_router_reply!(c, "Approve invoice #902?")

    assert {:ok, _} =
             RouterConversationInput.append_provider_input(
               c.workspace["default_group_id"],
               "im_provider:telegram:#{c.connect_id}:99",
               %{
                 content: "Approved",
                 role: "user",
                 no_wake: true,
                 session_id: c.ctx.session_id,
                 trusted_origin: %{
                   "provider" => "telegram",
                   "source_actor_type" => "provider_user",
                   "source_message_id" => "im_provider:telegram:#{c.connect_id}:99",
                   "agent_group_id" => c.workspace["default_group_id"],
                   "source_text" => "Approved",
                   "provider_context" => %{"connect_id" => c.connect_id}
                 }
               }
             )

    assert :ok = ProactiveUnreadFallback.perform(job2)
    settle_refute_receive({:telegram_sent, _})
  end

  test "skips fallback when matter becomes handled, automatic mode turns off, or notify was code/signal/away",
       c do
    # 1. Handled matter skips delivery.
    {key, _notify_req, _} = present_and_notify!(c, "handled-check-1")
    [job] = fallback_jobs()
    _reminder = append_router_reply!(c, "Need your OK on contract.")

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, c.workspace["default_group_id"], %{
               "action" => "handled",
               "key" => key,
               "generation" => job.args["generation"],
               "request_id" => "handled-1"
             })

    assert :ok = ProactiveUnreadFallback.perform(job)
    settle_refute_receive({:telegram_sent, _})

    # 2. Automatic messages turned off skips delivery.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
    {_key2, _, _} = present_and_notify!(c, "disabled-check-1")
    [job2] = fallback_jobs()
    _reminder2 = append_router_reply!(c, "Urgent customer question.")

    assert {:ok, %{"enabled" => false}} =
             Proactive.configure(c.user, %{}, c.workspace["default_group_id"], %{
               "enabled" => false,
               "request_id" => "off-1"
             })

    assert :ok = ProactiveUnreadFallback.perform(job2)
    settle_refute_receive({:telegram_sent, _})

    assert {:ok, %{"enabled" => true}} =
             Proactive.configure(c.user, %{}, c.workspace["default_group_id"], %{
               "enabled" => true,
               "request_id" => "on-1"
             })

    # 3. Verification codes, signals, and non-automatic matters never enqueue fallback.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))

    present_and_notify!(c, "code-1",
      pool: "code",
      assessment: %{"code" => true, "role" => "act", "cost" => "Code expires in 5m"}
    )

    present_and_notify!(c, "signal-1",
      pool: "signal",
      assessment: %{"signal" => true, "role" => "reference", "cost" => ""}
    )

    present_and_notify!(c, "manual-1", automatic: false)

    assert fallback_jobs() == []

    # 4. Away (`app_active == false`) does not enqueue fallback because Router sends directly.
    assert :ok = Accounts.Sessions.revoke(c.user["id"], c.session["id"])
    refute Accounts.present?(c.user["id"])

    present_and_notify!(c, "away-1")
    assert fallback_jobs() == []
  end

  test "a failing target does not crash perform or block remaining targets", c do
    bind_wechat!(c.workspace, c.user["id"])
    {_key, _notify_req, _} = present_and_notify!(c, "resilience-1")
    [job] = fallback_jobs()
    _reminder = append_router_reply!(c, "Please approve the staging deploy.")

    parent = SystemsRuntime.Proc.self()

    log =
      SystemsRuntime.Test.capture_log(fn ->
        assert :ok =
                 ProactiveUnreadFallback.deliver(job.args,
                   dispatch: fn _router, provider, _api, args ->
                     SystemsRuntime.Proc.send(
                       parent,
                       {:dispatched, provider, args["params"]["text"]}
                     )

                     case provider do
                       "wechat" ->
                         {:error,
                          ~s(clawbot sendmessage api error: errcode=-14 errmsg="private detail rate_limited retry_after=secret-text")}

                       "telegram" ->
                         {:error,
                          "Bad Request: private detail rate_limited retry_after=secret-text"}
                     end
                   end
                 )
      end)

    assert log =~
             ~r/proactive_unread_fallback provider=wechat outcome=error error_class=provider_error error_code=-14$/m

    assert log =~
             ~r/proactive_unread_fallback provider=telegram outcome=error error_class=provider_error$/m

    refute log =~ "private detail"
    refute log =~ "secret-text"
    refute log =~ "retry_after"
    refute log =~ "http_status=429"
    refute log =~ "Please approve"
    assert_received {:dispatched, "telegram", "Please approve the staging deploy."}
    assert_received {:dispatched, "wechat", "Please approve the staging deploy."}
  end

  test "proactive_unread_fallback sent logs attach opaque delivery metadata without body text",
       c do
    parent = SystemsRuntime.Proc.self()
    handler_id = :"fallback_sent_obs_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :logger.add_handler(handler_id, __MODULE__.FallbackLogCollector, %{
        parent: parent
      })

    on_exit(fn -> :logger.remove_handler(handler_id) end)

    {_key, _req, _notified} = present_and_notify!(c, "sent-obs")
    [job] = fallback_jobs()
    _reminder = append_router_reply!(c, "Private reminder body must not appear in metadata.")

    assert :ok =
             ProactiveUnreadFallback.deliver(job.args,
               dispatch: fn _router, _provider, _api, _args ->
                 {:ok,
                  %{
                    "id" => "pho_msg_obs_1",
                    "message_id" => "pho_msg_obs_1",
                    "status" => "dispatched",
                    "space" => %{"id" => "pho_spc_obs_1"}
                  }}
               end
             )

    assert_received {:fallback_log, :info,
                     "proactive_unread_fallback provider=telegram outcome=sent", meta}

    assert is_binary(meta[:connect_id]) and meta[:connect_id] != ""
    assert meta[:message_id] == "pho_msg_obs_1"
    assert meta[:space_id] == "pho_spc_obs_1"
    assert meta[:message_status] == "dispatched"
    refute inspect(meta) =~ "Private reminder body"
  end

  test "proactive_unread_fallback retains dedup claim on unknown/exception and releases only on definite not_sent with token ownership",
       c do
    url =
      SystemsRuntime.get_env(:comma_core, :task_share_rate_limit_redis_url) ||
        SystemsRuntime.fetch_env!(:salix_web, :site_rate_limit_redis_url)

    redis = start_supervised!({Redix, {url, [sync_connect: true]}}, id: :fallback_dedup_redis)
    prev_redis = SystemsRuntime.get_env(:comma_web, :unread_fallback_dedup_redis)
    SystemsRuntime.put_env(:comma_web, :unread_fallback_dedup_redis, redis)

    {_key, _req, _notified} = present_and_notify!(c, "dedup-unknown")
    [job_unknown] = fallback_jobs()
    rem_unknown = append_router_reply!(c, "Unknown delivery reminder.")

    dedup_key_for = fn seq ->
      "comma:unread_fallback:sent:#{c.workspace["id"]}:#{c.home}:#{seq}:#{c.connect_id}"
    end

    on_exit(fn ->
      if is_nil(prev_redis),
        do: SystemsRuntime.delete_env(:comma_web, :unread_fallback_dedup_redis),
        else: SystemsRuntime.put_env(:comma_web, :unread_fallback_dedup_redis, prev_redis)

      case Redix.start_link(url, sync_connect: true) do
        {:ok, cleanup} ->
          try do
            Redix.command(cleanup, ["DEL", dedup_key_for.(rem_unknown["seq"])])
          after
            Redix.stop(cleanup)
          end

        _ ->
          :ok
      end
    end)

    parent = SystemsRuntime.Proc.self()

    # 1. imessage_delivery_unknown keeps dedup claim: second deliver is skipped as duplicate.
    assert :ok =
             ProactiveUnreadFallback.deliver(job_unknown.args,
               dispatch: fn _router, _provider, _api, _args ->
                 SystemsRuntime.Proc.send(parent, {:dispatch_call, :unknown})

                 {:error,
                  %{
                    "code" => "imessage_delivery_unknown",
                    "delivery_status" => "unknown",
                    "retryable" => false
                  }}
               end
             )

    assert_received {:dispatch_call, :unknown}

    assert :ok =
             ProactiveUnreadFallback.deliver(job_unknown.args,
               dispatch: fn _router, _provider, _api, _args ->
                 SystemsRuntime.Proc.send(parent, {:dispatch_call, :should_not_run})
                 {:ok, %{}}
               end
             )

    refute_received {:dispatch_call, :should_not_run}

    # 2. Exception during dispatch also retains dedup claim.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
    {_k2, _r2, _n2} = present_and_notify!(c, "dedup-exc")
    [job_exc] = fallback_jobs()
    rem_exc = append_router_reply!(c, "Exception delivery reminder.")

    on_exit(fn ->
      case Redix.start_link(url, sync_connect: true) do
        {:ok, cleanup} ->
          try do
            Redix.command(cleanup, ["DEL", dedup_key_for.(rem_exc["seq"])])
          after
            Redix.stop(cleanup)
          end

        _ ->
          :ok
      end
    end)

    assert :ok =
             ProactiveUnreadFallback.deliver(job_exc.args,
               dispatch: fn _router, _provider, _api, _args ->
                 SystemsRuntime.Proc.send(parent, {:dispatch_call, :exc})
                 raise "boom"
               end
             )

    assert_received {:dispatch_call, :exc}

    assert :ok =
             ProactiveUnreadFallback.deliver(job_exc.args,
               dispatch: fn _router, _provider, _api, _args ->
                 SystemsRuntime.Proc.send(parent, {:dispatch_call, :exc_retry})
                 {:ok, %{}}
               end
             )

    refute_received {:dispatch_call, :exc_retry}

    # 3. Definite not_sent releases claim when token still matches, allowing retry.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
    {_k3, _r3, _n3} = present_and_notify!(c, "dedup-notsent")
    [job_notsent] = fallback_jobs()
    rem_notsent = append_router_reply!(c, "Not-sent delivery reminder.")

    on_exit(fn ->
      case Redix.start_link(url, sync_connect: true) do
        {:ok, cleanup} ->
          try do
            Redix.command(cleanup, ["DEL", dedup_key_for.(rem_notsent["seq"])])
          after
            Redix.stop(cleanup)
          end

        _ ->
          :ok
      end
    end)

    assert :ok =
             ProactiveUnreadFallback.deliver(job_notsent.args,
               dispatch: fn _router, _provider, _api, _args ->
                 SystemsRuntime.Proc.send(parent, {:dispatch_call, :notsent_1})
                 {:error, %{"code" => "imessage_send_rejected", "delivery_status" => "not_sent"}}
               end
             )

    assert_received {:dispatch_call, :notsent_1}

    assert :ok =
             ProactiveUnreadFallback.deliver(job_notsent.args,
               dispatch: fn _router, _provider, _api, _args ->
                 SystemsRuntime.Proc.send(parent, {:dispatch_call, :notsent_2})
                 {:ok, %{"message_id" => "ok-2"}}
               end
             )

    assert_received {:dispatch_call, :notsent_2}

    # 4. Token ownership check: if another owner overwrote the key, release must not delete it.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
    {_k4, _r4, _n4} = present_and_notify!(c, "dedup-token")
    [job_token] = fallback_jobs()
    rem_token = append_router_reply!(c, "Token ownership reminder.")
    token_key = dedup_key_for.(rem_token["seq"])

    on_exit(fn ->
      case Redix.start_link(url, sync_connect: true) do
        {:ok, cleanup} ->
          try do
            Redix.command(cleanup, ["DEL", token_key])
          after
            Redix.stop(cleanup)
          end

        _ ->
          :ok
      end
    end)

    assert :ok =
             ProactiveUnreadFallback.deliver(job_token.args,
               dispatch: fn _router, _provider, _api, _args ->
                 assert {:ok, "OK"} = Redix.command(redis, ["SET", token_key, "newer-owner"])
                 {:error, %{"code" => "imessage_send_rejected", "delivery_status" => "not_sent"}}
               end
             )

    assert {:ok, "newer-owner"} = Redix.command(redis, ["GET", token_key])

    # 5. Strict whitelist: ambiguous cross-channel errors (WeChat/LINE/Telegram strings, Req.TransportError)
    #    must NOT release the dedup claim.
    for {ambiguous_error, idx} <-
          Enum.with_index(
            [
              "WeChat is temporarily unreachable. Try again later.",
              "LINE API HTTP 500: upstream",
              "provider HTTP 502: bad gateway",
              %Req.TransportError{reason: :closed}
            ],
            1
          ) do
      Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
      {_ka, _ra, _na} = present_and_notify!(c, "dedup-ambig-#{idx}")
      [job_ambig] = fallback_jobs()
      rem_ambig = append_router_reply!(c, "Ambiguous error reminder #{idx}.")
      ambig_key = dedup_key_for.(rem_ambig["seq"])

      on_exit(fn ->
        case Redix.start_link(url, sync_connect: true) do
          {:ok, cleanup} ->
            try do
              Redix.command(cleanup, ["DEL", ambig_key])
            after
              Redix.stop(cleanup)
            end

          _ ->
            :ok
        end
      end)

      assert :ok =
               ProactiveUnreadFallback.deliver(job_ambig.args,
                 dispatch: fn _router, _provider, _api, _args ->
                   SystemsRuntime.Proc.send(parent, {:ambig_call, idx, :first})
                   {:error, ambiguous_error}
                 end
               )

      assert_received {:ambig_call, ^idx, :first}

      assert :ok =
               ProactiveUnreadFallback.deliver(job_ambig.args,
                 dispatch: fn _router, _provider, _api, _args ->
                   SystemsRuntime.Proc.send(parent, {:ambig_call, idx, :second})
                   {:ok, %{}}
                 end
               )

      refute_received {:ambig_call, ^idx, :second}
    end
  end

  test "multi-handoff batch delivers combined Router reply exactly once across sibling jobs", c do
    # Reproduces a 3-matter ProactiveCheck batch where all mail.present events land
    # before the Router decides on them and emits one combined Home reminder.
    {key_a, gen_a} = present_only!(c, "batch-a")
    {key_b, gen_b} = present_only!(c, "batch-b")
    {key_c, gen_c} = present_only!(c, "batch-c")

    group = c.workspace["default_group_id"]

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_b,
               "generation" => gen_b,
               "request_id" => "notify-batch-b",
               "reason" => "Action needed on B"
             })

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_a,
               "generation" => gen_a,
               "request_id" => "notify-batch-a",
               "reason" => "Action needed on A"
             })

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "snooze",
               "key" => key_c,
               "generation" => gen_c,
               "request_id" => "snooze-batch-c",
               "run_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
               "reason" => "Wait on C"
             })

    combined_text = "Two items need your input: approve B and sign off on A."
    _reminder = append_router_reply!(c, combined_text)

    assert [job_b, job_a] = fallback_jobs()
    assert job_b.args["key"] == key_b
    assert job_a.args["key"] == key_a

    # First sibling delivers the combined Router reminder; second sibling deduplicates it.
    assert :ok = ProactiveUnreadFallback.perform(job_b)
    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => sent_text}})
    assert sent_text == combined_text

    assert :ok = ProactiveUnreadFallback.perform(job_a)
    settle_refute_receive({:telegram_sent, _})
  end

  test "multi-handoff batch keeps separate replies aligned and blocks cross-turn leaks on silent turns",
       c do
    group = c.workspace["default_group_id"]

    # 1. Two matters presented together, handled with two separate visible replies.
    {key_a, gen_a} = present_only!(c, "sep-a")
    {key_b, gen_b} = present_only!(c, "sep-b")

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_a,
               "generation" => gen_a,
               "request_id" => "notify-sep-a",
               "reason" => "A needs reply"
             })

    _reply_a = append_router_reply!(c, "Reminder for matter A.")

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_b,
               "generation" => gen_b,
               "request_id" => "notify-sep-b",
               "reason" => "B needs reply"
             })

    _reply_b = append_router_reply!(c, "Reminder for matter B.")

    assert [job_a, job_b] = fallback_jobs()

    assert :ok = ProactiveUnreadFallback.perform(job_a)
    settle_receive({:telegram_sent, %{"text" => "Reminder for matter A."}})

    assert :ok = ProactiveUnreadFallback.perform(job_b)
    settle_receive({:telegram_sent, %{"text" => "Reminder for matter B."}})

    # 2. Silent turn A followed by a later handoff B must never forward B's reply for A.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
    {_key_silent, _req_silent, _} = present_and_notify!(c, "silent-turn-a")
    {_key_later, _req_later, _} = present_and_notify!(c, "later-turn-b")
    _reply_later = append_router_reply!(c, "Reminder only for later turn B.")

    assert [job_silent, job_later] = fallback_jobs()

    assert :ok = ProactiveUnreadFallback.perform(job_silent)
    settle_refute_receive({:telegram_sent, _})

    assert :ok = ProactiveUnreadFallback.perform(job_later)
    settle_receive({:telegram_sent, %{"text" => "Reminder only for later turn B."}})
  end

  test "same-batch silent handoff after an earlier reply never steals the earlier reply", c do
    group = c.workspace["default_group_id"]

    # Same-batch silent B after A already replied must not steal A's reply.
    {key_x, gen_x} = present_only!(c, "half-silent-x")
    {key_y, gen_y} = present_only!(c, "half-silent-y")

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_x,
               "generation" => gen_x,
               "request_id" => "notify-half-silent-x",
               "reason" => "X needs reply"
             })

    _reply_x = append_router_reply!(c, "Reminder strictly for X.")

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_y,
               "generation" => gen_y,
               "request_id" => "notify-half-silent-y",
               "reason" => "Y stayed silent"
             })

    assert [_job_x, job_y] = fallback_jobs()

    assert :ok = ProactiveUnreadFallback.perform(job_y)
    settle_refute_receive({:telegram_sent, _})
  end

  test "interleaved multi-handoff traces never steal another matter's out-of-order reply or let another matter's Telegram send suppress fallback" do
    router = "agent-router"
    connect = "conn-tg-1"
    key_a = "slack:matter-a"
    key_b = "slack:matter-b"

    present = fn seq, key ->
      %{
        "seq" => seq,
        "actor_type" => "system",
        "kind" => "app_event",
        "metadata" => %{"event_type" => "mail.present", "mail_source" => key}
      }
    end

    notify = fn seq, key ->
      %{
        "seq" => seq,
        "actor_type" => "system",
        "kind" => "app_event",
        "metadata" => %{"event_type" => "mail.notify", "mail_source" => key}
      }
    end

    reply = fn seq, text ->
      %{
        "seq" => seq,
        "actor_type" => "agent",
        "agent_id" => router,
        "content" => [%{"type" => "text", "text" => text}]
      }
    end

    provider_msg = fn seq, cid ->
      %{
        "seq" => seq,
        "actor_type" => "system",
        "kind" => "app_event",
        "metadata" => %{"event_type" => "provider.message", "connect_id" => cid},
        "platform_message" => %{"role" => "assistant"}
      }
    end

    # Counterexample A: silent A preceded by B's out-of-order reply before notify(B)
    # must NEVER steal reply_B for A.
    trace_a = [
      present.(11, key_b),
      reply.(12, "Reply strictly for B"),
      notify.(13, key_b),
      notify.(14, key_a)
    ]

    assert :not_found = ProactiveUnreadFallback.find_reminder_message(trace_a, router, key_a)

    assert {:ok, 12, "Reply strictly for B"} =
             ProactiveUnreadFallback.find_reminder_message(trace_a, router, key_b)

    # Counterexample B1: Matter B sent directly to Telegram BEFORE Matter A's turn
    # must NOT suppress Matter A's Telegram fallback.
    trace_b1 = [
      present.(11, key_b),
      notify.(12, key_b),
      reply.(13, "Reminder B"),
      provider_msg.(14, connect),
      notify.(15, key_a),
      reply.(16, "Reminder A")
    ]

    assert {:ok, 16, "Reminder A"} =
             ProactiveUnreadFallback.find_reminder_message(trace_b1, router, key_a)

    refute ProactiveUnreadFallback.already_sent_to_connect?(trace_b1, connect, key_a, 16)
    assert ProactiveUnreadFallback.already_sent_to_connect?(trace_b1, connect, key_b, 13)

    # Counterexample B2: Later Matter B sent to Telegram AFTER Matter A's turn
    # must NOT suppress Matter A's Telegram fallback.
    trace_b2 = [
      notify.(11, key_a),
      reply.(12, "Reminder A"),
      present.(13, key_b),
      notify.(14, key_b),
      reply.(15, "Reminder B"),
      provider_msg.(16, connect)
    ]

    assert {:ok, 12, "Reminder A"} =
             ProactiveUnreadFallback.find_reminder_message(trace_b2, router, key_a)

    refute ProactiveUnreadFallback.already_sent_to_connect?(trace_b2, connect, key_a, 12)
    assert ProactiveUnreadFallback.already_sent_to_connect?(trace_b2, connect, key_b, 15)

    # Legitimate same-turn direct send (before or after Router reply) still suppresses duplicate fallback.
    trace_same_before = [notify.(11, key_a), provider_msg.(12, connect), reply.(13, "Reminder A")]
    assert ProactiveUnreadFallback.already_sent_to_connect?(trace_same_before, connect, key_a, 13)

    trace_same_after = [notify.(11, key_a), reply.(12, "Reminder A"), provider_msg.(13, connect)]
    assert ProactiveUnreadFallback.already_sent_to_connect?(trace_same_after, connect, key_a, 12)

    user_msg = fn seq, text ->
      %{
        "seq" => seq,
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => text}]
      }
    end

    # Another matter presented without notify before own notify must never steal B's reply for A.
    trace_present_without_notify = [
      present.(11, key_b),
      reply.(12, "Unrelated login link for B"),
      notify.(13, key_a)
    ]

    assert :not_found =
             ProactiveUnreadFallback.find_reminder_message(
               trace_present_without_notify,
               router,
               key_a
             )

    # A later batch's present after own notify stops forward search.
    trace_other_present_after = [
      notify.(11, key_a),
      present.(12, key_b),
      notify.(13, key_b),
      reply.(14, "Reminder strictly for B")
    ]

    assert :not_found =
             ProactiveUnreadFallback.find_reminder_message(
               trace_other_present_after,
               router,
               key_a
             )

    # Without own notify in the window, a human turn or another matter's present stops search.
    assert :not_found =
             ProactiveUnreadFallback.find_reminder_message(
               [user_msg.(11, "What do these PRs do?"), reply.(12, "Answer")],
               router,
               key_a
             )

    assert :not_found =
             ProactiveUnreadFallback.find_reminder_message(
               [present.(11, key_b), reply.(12, "Unrelated B")],
               router,
               key_a
             )

    # A human conversation turn before or after notify stops attribution.
    trace_human_after = [
      notify.(11, key_a),
      user_msg.(12, "What do these PRs do?"),
      reply.(13, "Answer")
    ]

    assert :not_found =
             ProactiveUnreadFallback.find_reminder_message(trace_human_after, router, key_a)

    trace_human_before = [
      user_msg.(11, "What do these PRs do?"),
      reply.(12, "Answer"),
      notify.(13, key_a)
    ]

    assert :not_found =
             ProactiveUnreadFallback.find_reminder_message(trace_human_before, router, key_a)

    # Own present scopes out earlier unrelated matters while keeping own out-of-order reply.
    trace_own_present_scoping = [
      present.(11, key_b),
      reply.(12, "Unrelated B"),
      present.(13, key_a),
      reply.(14, "Own reminder A"),
      notify.(15, key_a)
    ]

    assert {:ok, 14, "Own reminder A"} =
             ProactiveUnreadFallback.find_reminder_message(
               trace_own_present_scoping,
               router,
               key_a
             )
  end

  test "owner message posted before the reminder does not suppress unread fallback", c do
    group = c.workspace["default_group_id"]
    {key, gen} = present_only!(c, "pre-msg-1")

    # Owner sent an unrelated message after mail.present but BEFORE notify/reminder.
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "Quick unrelated check"
             })

    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key,
               "generation" => gen,
               "request_id" => "notify-pre-msg-1",
               "reason" => "Action needed now"
             })

    [job] = fallback_jobs()
    reminder_text = "Your Vanta compliance task is due in 3 days."
    _reminder = append_router_reply!(c, reminder_text)

    assert :ok = ProactiveUnreadFallback.perform(job)
    settle_receive({:telegram_sent, %{"text" => ^reminder_text}})
  end

  defp present_only!(c, thread_id) do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key = MailInteraction.key("slack", thread_id)

    assert {:ok, presented} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{
                 "role" => "act",
                 "cost" => "Teammate waiting now",
                 "reversible" => false,
                 "code" => false,
                 "signal" => false
               },
               "key" => key,
               "request_id" => "present-#{thread_id}",
               "text" => "Background handoff for #{thread_id}",
               "subject" => "Subject #{thread_id}",
               "account_id" => "slack",
               "thread_id" => thread_id,
               "message_id" => "v1",
               "source_url" => ""
             })

    {key, presented["generation"]}
  end

  defp bind_wechat!(workspace, owner_id) do
    connect_id = "imc1_wx_fallback"

    assert {:ok, _} =
             SalixStore.CasRecord.create(
               SalixStore.Keys.ctl_im_connect(workspace["default_group_id"], connect_id),
               %{
                 "tenant_id" => workspace["salix_tenant_id"],
                 "group_id" => workspace["default_group_id"],
                 "connect_id" => connect_id,
                 "provider" => "wechat",
                 "managed_by" => "comma_product",
                 "owner_user_id" => owner_id,
                 "wechat_id" => "wx_owner",
                 "status" => "connected",
                 "latest_context_token" => "ctx-1"
               }
             )

    assert :ok = Comma.WeChatLinks.put(workspace, connect_id, nil)
    connect_id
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
               %{"id" => telegram_user_id, "username" => "alex"},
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

  test "snoozes unread personal IM fallback across local night quiet hours and delivers during daytime if still unread",
       c do
    now = SystemsClock.utc_now()

    zones = ~w(
      Pacific/Honolulu
      America/Anchorage
      America/Los_Angeles
      America/Denver
      America/Chicago
      America/New_York
      America/Sao_Paulo
      Europe/London
      Europe/Berlin
      Asia/Dubai
      Asia/Kolkata
      Asia/Singapore
      Asia/Tokyo
      Australia/Sydney
      Pacific/Auckland
    )

    night_tz =
      Enum.find(zones, fn tz ->
        {:ok, local} = DateTime.shift_zone(now, tz)
        local.hour >= 22 or local.hour < 8
      end)

    day_tz =
      Enum.find(zones, fn tz ->
        {:ok, local} = DateTime.shift_zone(now, tz)
        local.hour in 10..20
      end)

    assert is_binary(night_tz) and is_binary(day_tz)

    profile =
      Repo.insert!(%Comma.Data.RecommendationProfile{
        workspace_id: c.workspace["id"],
        user_id: c.user["id"],
        timezone: night_tz,
        relevance_mode: "member",
        sources: [],
        source_revision: 1,
        snapshot_source_revision: 1
      })

    {_key, _req, _notified} =
      present_and_notify!(c, "qh-boundary",
        pool: "ordinary",
        assessment: %{
          "role" => "act",
          "cost" => "Needs review",
          "reversible" => true,
          "code" => false,
          "signal" => false
        }
      )

    append_router_reply!(c, "Ordinary reminder during quiet hours.")
    [job] = fallback_jobs()

    # Inside quiet hours: must snooze, ZERO Telegram sends!
    assert {:snooze, delay_s} = ProactiveUnreadFallback.perform(job)
    assert delay_s >= 60
    refute_received {:telegram_sent, _}

    # Outside quiet hours (morning/daytime): still unread -> delivers cleanly.
    profile |> Ecto.Changeset.change(timezone: day_tz) |> Repo.update!()
    assert :ok = ProactiveUnreadFallback.perform(job)
    assert_received {:telegram_sent, %{"text" => text}}
    assert text =~ "Ordinary reminder during quiet hours."
  end

  test "direct_home stages key/generation in router_context, strips card fallback & Notebook footer on fallback, and supports 0s offline dispatch",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key = MailInteraction.key("github", "direct-card-1")

    assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

    {:ok, normalized_content} =
      SalixIM.ConversationQuestion.normalize_agent_content([
        %{
          "type" => "text",
          "text" =>
            "zanwei 请你评审 PR #7650。\n\n其余事项见 [Notebook.md](comma:system-file/Comma/Notebook.md)。"
        },
        %{
          "type" => "question",
          "prompt" => "要怎么推进？",
          "choices" => [
            %{"id" => "proceed", "label" => "拉取 PR 排查", "recommended" => true},
            %{"id" => "dismiss", "label" => "先不用", "action" => "close"}
          ],
          "multi_select" => false,
          "allow_other" => true,
          "skip_behavior" => "dismiss"
        }
      ])

    assert {:ok, direct} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{
                 "role" => "act",
                 "cost" => "Release blocked",
                 "reversible" => false
               },
               "key" => key,
               "request_id" => "present-direct-card-1",
               "account_id" => "github",
               "thread_id" => "direct-card-1",
               "message_id" => "m1",
               "subject" => "PR #7650",
               "source_url" => "https://github.com/AFK-surf/Cue/pull/7650",
               "text" => "zanwei 请你评审 PR #7650。",
               "direct_home" => %{
                 "content" => SalixIM.ConversationQuestion.mark_independent(normalized_content),
                 "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
                 "kind" => "reserve",
                 "reason" => "Release blocked",
                 "client_request_prefix" => "proactive-direct:",
                 "context_key_prefix" => "proactive-direct-ctx:",
                 "event_type" => "proactive_direct_notified",
                 "advise_router" => false,
                 "router_context" => %{"timezone" => "Asia/Shanghai"}
               }
             })

    assert is_binary(direct["home_message_id"])

    # Silent context note carries key + generation + caller router_context.
    {:ok, msgs} = Conversations.list_group_conversation_messages(group, c.home)

    ctx_msg =
      Enum.find(
        msgs,
        &(get_in(&1, ["metadata", "event_type"]) == "proactive_direct_notified")
      )

    assert ctx_msg["metadata"]["context_only"] == true
    assert ctx_msg["agent_input"][:no_wake] == true or ctx_msg["agent_input"]["no_wake"] == true

    ctx_payload =
      Jason.decode!(ctx_msg["agent_input"][:content] || ctx_msg["agent_input"]["content"])

    assert ctx_payload["key"] == key
    assert ctx_payload["generation"] == direct["generation"]
    assert ctx_payload["timezone"] == "Asia/Shanghai"
    assert ctx_payload["msg_id"] == direct["home_message_id"]

    # Online delayed dispatch (180s) schedules in the future without reconcile clobbering read_seq.
    assert {:ok, delayed_job} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key,
               direct,
               "present-direct-card-1-online"
             )

    assert [reloaded_delayed] = fallback_jobs()
    assert reloaded_delayed.id == delayed_job.id
    assert reloaded_delayed.state == "scheduled"

    delayed_diff =
      DateTime.diff(reloaded_delayed.scheduled_at, reloaded_delayed.inserted_at, :second)

    assert delayed_diff >= 175 and delayed_diff <= 300
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveUnreadFallback"))

    # Revoke desktop session so Accounts.present? is genuinely false, proving ignore_presence: true.
    assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
    refute Accounts.present?(c.user["id"])

    # Offline immediate dispatch (delay_seconds: 0, ignore_presence: true) forwards cleanly
    # without card fallback options or Home-only Notebook.md footer.
    assert {:ok, job} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key,
               direct,
               "present-direct-card-1",
               delay_seconds: 0,
               ignore_presence: true
             )

    assert [reloaded_job] = fallback_jobs()
    assert reloaded_job.id == job.id
    assert reloaded_job.state == "available"
    assert abs(DateTime.diff(reloaded_job.scheduled_at, reloaded_job.inserted_at, :second)) <= 2
    assert :ok = ProactiveUnreadFallback.perform(reloaded_job)
    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => sent_text}})
    assert sent_text == "zanwei 请你评审 PR #7650。"
    refute sent_text =~ "Notebook.md"
    refute sent_text =~ "要怎么推进"
    refute sent_text =~ "先不用"

    # Adjacent second direct_home reminder is NOT suppressed by the first one.
    key2 = MailInteraction.key("github", "direct-card-2")

    assert {:ok, direct2} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{
                 "role" => "act",
                 "cost" => "Hotfix waiting",
                 "reversible" => false
               },
               "key" => key2,
               "request_id" => "present-direct-card-2",
               "account_id" => "github",
               "thread_id" => "direct-card-2",
               "message_id" => "m2",
               "subject" => "PR #7651",
               "source_url" => "https://github.com/AFK-surf/Cue/pull/7651",
               "text" => "第二个紧急提醒 PR #7651。",
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => "第二个紧急提醒 PR #7651。"}],
                 "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
                 "kind" => "reserve",
                 "reason" => "Hotfix waiting",
                 "client_request_prefix" => "proactive-direct:",
                 "context_key_prefix" => "proactive-direct-ctx:",
                 "event_type" => "proactive_direct_notified",
                 "advise_router" => false,
                 "router_context" => %{}
               }
             })

    assert {:ok, job2} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key2,
               direct2,
               "present-direct-card-2",
               delay_seconds: 0,
               ignore_presence: true
             )

    assert :ok = ProactiveUnreadFallback.perform(job2)
    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => "第二个紧急提醒 PR #7651。"}})
  end

  test "direct_home atomic owner gate rejects with zero budget spend on concurrent Home or IM user message",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]

    {:ok, %{"bounds" => bounds}} =
      Conversations.list_group_conversation_message_page(group, c.home, limit: 1)

    snap_seq = (bounds && bounds["tail_seq"]) || 0

    # Non-owner agent message does not trip the owner gate.
    _ = append_router_reply!(c, "System status note")

    key_ok = MailInteraction.key("slack", "gate-ok-1")

    assert {:ok, _} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "ordinary",
               "assessment" => %{"role" => "act", "reversible" => true},
               "key" => key_ok,
               "request_id" => "req-gate-ok-1",
               "account_id" => "slack",
               "thread_id" => "gate-ok-1",
               "message_id" => "m1",
               "subject" => "Gate OK",
               "text" => "Allowed when no owner spoke",
               "direct_home" => %{
                 "if_no_owner_after_seq" => snap_seq,
                 "content" => [%{"type" => "text", "text" => "Allowed when no owner spoke"}],
                 "reason" => "ok"
               }
             })

    {:ok, %{"bounds" => bounds2}} =
      Conversations.list_group_conversation_message_page(group, c.home, limit: 1)

    snap_seq2 = bounds2["tail_seq"]

    # Owner speaks after snapshot -> atomic gate rejects direct_home without mutating entries.
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "PR #7660 我已经自己合了"
             })

    key_blocked = MailInteraction.key("slack", "gate-blocked-1")

    assert {:error, :direct_home_owner_activity} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{
                 "role" => "act",
                 "reversible" => false,
                 "cost" => "Blocking release"
               },
               "key" => key_blocked,
               "request_id" => "req-gate-blocked-1",
               "account_id" => "slack",
               "thread_id" => "gate-blocked-1",
               "message_id" => "m2",
               "subject" => "Gate Blocked",
               "text" => "Should escalate to Router",
               "direct_home" => %{
                 "if_no_owner_after_seq" => snap_seq2,
                 "content" => [%{"type" => "text", "text" => "Should escalate to Router"}],
                 "reason" => "blocked"
               }
             })

    {:ok, conv_after_blocked} = Conversations.get_group_conversation_record(group, c.home)
    refute Map.has_key?(MailInteraction.entries(conv_after_blocked), key_blocked)

    # Even if hot messages are archived (clearing payload in PG), the missing seq range
    # after snap_seq2 MUST fail closed rather than passing on [].
    assert {:ok, archive} = ConversationServer.archive_messages(group, c.home)
    assert is_integer(archive.first_seq) and is_integer(archive.last_seq)
    assert archive.last_seq >= snap_seq2 + 1

    key_archived = MailInteraction.key("slack", "gate-archived-1")

    assert {:error, :direct_home_owner_activity} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{
                 "role" => "act",
                 "reversible" => false,
                 "cost" => "Blocking release"
               },
               "key" => key_archived,
               "request_id" => "req-gate-archived-1",
               "account_id" => "slack",
               "thread_id" => "gate-archived-1",
               "message_id" => "m3",
               "subject" => "Gate Archived",
               "text" => "Must reject when window archived",
               "direct_home" => %{
                 "if_no_owner_after_seq" => snap_seq2,
                 "content" => [%{"type" => "text", "text" => "Must reject when window archived"}],
                 "reason" => "archived"
               }
             })

    {:ok, conv_after_archived} = Conversations.get_group_conversation_record(group, c.home)
    refute Map.has_key?(MailInteraction.entries(conv_after_archived), key_archived)
  end

  test "pure close choice and dismiss skip fold a proactive question card without waking the Router, while other text or normal choice still wakes it",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]

    {:ok, content} =
      SalixIM.ConversationQuestion.normalize_agent_content([
        %{"type" => "text", "text" => "PR #7700 等你审。"},
        %{
          "type" => "question",
          "prompt" => "怎么处理？",
          "choices" => [
            %{"id" => "proceed", "label" => "帮我拉分支看", "recommended" => true},
            %{"id" => "dismiss", "label" => "先不用", "action" => "close"}
          ],
          "multi_select" => false,
          "allow_other" => true,
          "skip_behavior" => "dismiss"
        }
      ])

    post_q = fn ->
      {:ok, msg} =
        ConversationServer.append_group_conversation_message(group, c.home, %{
          "actor_type" => "agent",
          "agent_id" => router,
          "content" => SalixIM.ConversationQuestion.mark_independent(content),
          "delivery_filter" => %{"participant_ids" => []}
        })

      msg["message_id"]
    end

    # 1) Pure close choice -> stored, zero Router delivery targets.
    q1 = post_q.()

    assert {:ok, res1} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q1,
               "content" => [
                 %{"type" => "text", "text" => "先不用"},
                 %{
                   "type" => "question_answer",
                   "question_message_id" => q1,
                   "choice_ids" => ["dismiss"]
                 }
               ]
             })

    {:ok, msg1} = Conversations.get_group_conversation_message(group, c.home, res1["message_id"])
    assert get_in(msg1, ["delivery_filter", "participant_ids"]) == []

    # 2) Pure skip on skip_behavior: "dismiss" -> stored, zero Router delivery targets.
    q2 = post_q.()

    assert {:ok, res2} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q2,
               "content" => [
                 %{
                   "type" => "question_answer",
                   "question_message_id" => q2,
                   "choice_ids" => [],
                   "skipped" => true
                 }
               ]
             })

    {:ok, msg2} = Conversations.get_group_conversation_message(group, c.home, res2["message_id"])
    assert get_in(msg2, ["delivery_filter", "participant_ids"]) == []

    # 3) Normal proceed choice -> wakes Router participant.
    q3 = post_q.()

    assert {:ok, res3} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q3,
               "content" => [
                 %{"type" => "text", "text" => "帮我拉分支看"},
                 %{
                   "type" => "question_answer",
                   "question_message_id" => q3,
                   "choice_ids" => ["proceed"]
                 }
               ]
             })

    {:ok, msg3} = Conversations.get_group_conversation_message(group, c.home, res3["message_id"])
    assert length(get_in(msg3, ["delivery_filter", "participant_ids"]) || []) == 1

    # 4) Close choice with non-blank other note -> still wakes Router participant.
    q4 = post_q.()

    assert {:ok, res4} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q4,
               "content" => [
                 %{"type" => "text", "text" => "先不用，明天上午 10 点提醒我"},
                 %{
                   "type" => "question_answer",
                   "question_message_id" => q4,
                   "choice_ids" => ["dismiss"],
                   "other" => "明天上午 10 点提醒我"
                 }
               ]
             })

    {:ok, msg4} = Conversations.get_group_conversation_message(group, c.home, res4["message_id"])
    assert length(get_in(msg4, ["delivery_filter", "participant_ids"]) || []) == 1

    # 5) Malformed question_answer payloads return :bad_request instead of crashing before validation.
    q5 = post_q.()

    assert {:error, {:bad_request, _}} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q5,
               "content" => [
                 %{
                   "type" => "question_answer",
                   "question_message_id" => q5,
                   "choice_ids" => ["dismiss"],
                   "other" => %{"unexpected" => true}
                 }
               ]
             })

    assert {:error, {:bad_request, _}} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q5,
               "content" => [
                 %{
                   "type" => "question_answer",
                   "question_message_id" => q5,
                   "choice_ids" => "dismiss"
                 }
               ]
             })

    # 6) Bound still.fail card close when station is offline (:fallback_to_router) MUST wake Router
    # with stillfail_sync_error instead of being silently folded.
    {:ok, bound_q} =
      ConversationServer.append_group_conversation_message(group, c.home, %{
        "actor_type" => "agent",
        "agent_id" => router,
        "content" => SalixIM.ConversationQuestion.mark_independent(content),
        "metadata" => %{
          "station_task_question" => %{
            "conversation_id" => "station:dev_offline_test:CHAT/1",
            "close_choice_ids" => ["dismiss"]
          }
        },
        "delivery_filter" => %{"participant_ids" => []}
      })

    assert {:ok, bound_res} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => bound_q["message_id"],
               "content" => [
                 %{"type" => "text", "text" => "先不用"},
                 %{
                   "type" => "question_answer",
                   "question_message_id" => bound_q["message_id"],
                   "choice_ids" => ["dismiss"]
                 }
               ]
             })

    {:ok, bound_msg} =
      Conversations.get_group_conversation_message(group, c.home, bound_res["message_id"])

    assert is_binary(get_in(bound_msg, ["metadata", "stillfail_sync_error"]))
    assert length(get_in(bound_msg, ["delivery_filter", "participant_ids"]) || []) == 1

    # 7) Malformed payloads on an unanswered bound still.fail card return :bad_request BEFORE station sync.
    {:ok, bound_q2} =
      ConversationServer.append_group_conversation_message(group, c.home, %{
        "actor_type" => "agent",
        "agent_id" => router,
        "content" => SalixIM.ConversationQuestion.mark_independent(content),
        "metadata" => %{
          "station_task_question" => %{
            "conversation_id" => "station:dev_offline_test:CHAT/2",
            "close_choice_ids" => ["dismiss"]
          }
        },
        "delivery_filter" => %{"participant_ids" => []}
      })

    assert {:error, {:bad_request, _}} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => bound_q2["message_id"],
               "content" => [
                 %{
                   "type" => "question_answer",
                   "question_message_id" => bound_q2["message_id"],
                   "choice_ids" => "dismiss"
                 }
               ]
             })

    assert {:error, {:bad_request, _}} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => bound_q2["message_id"],
               "content" => [
                 %{
                   "type" => "question_answer",
                   "question_message_id" => bound_q2["message_id"],
                   "choice_ids" => ["dismiss"],
                   "other" => %{"bad" => true}
                 }
               ]
             })

    assert {:error, {:bad_request, _}} =
             RouterConversationInput.append_user_message(group, %{
               "reply_to_message_id" => q5,
               "content" => [
                 %{
                   "type" => "question_answer",
                   "question_message_id" => bound_q2["message_id"],
                   "choice_ids" => ["dismiss"]
                 }
               ]
             })
  end

  test "same-line Notebook footer stripping preserves reminder prose and deliver recovers stale direct_home after_seq",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]

    assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

    # Case 1: Same-line known footer sentence is stripped while keeping the reminder prose.
    key1 = MailInteraction.key("github", "same-line-nb-1")

    assert {:ok, direct1} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key1,
               "request_id" => "same-line-nb-1",
               "account_id" => "github",
               "thread_id" => "same-line-nb-1",
               "message_id" => "m1",
               "subject" => "PR #42",
               "text" => "请审 PR #42。其余事项见 [Notebook.md](comma:system-file/Comma/Notebook.md)。",
               "direct_home" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" =>
                       "请审 PR #42。其余事项见 [Notebook.md](comma:system-file/Comma/Notebook.md)。"
                   }
                 ],
                 "reason" => "Urgent"
               }
             })

    # Also prove deliver/2 recovers when after_seq was accidentally >= presented_seq
    # (e.g. transient committed_entry read failure during maybe_enqueue).
    {:ok, msg1} =
      Conversations.get_group_conversation_message(group, c.home, direct1["home_message_id"])

    assert :ok =
             ProactiveUnreadFallback.deliver(%{
               "workspace_id" => c.workspace["id"],
               "group_id" => group,
               "home_id" => c.home,
               "owner_user_id" => c.user["id"],
               "key" => key1,
               "generation" => direct1["generation"],
               "notify_request_id" => "same-line-nb-1",
               "after_seq" => msg1["seq"] + 1
             })

    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => "请审 PR #42。"}})

    # Case 2: Same-line custom phrasing with Notebook link removes only the link, never wiping prose.
    key2 = MailInteraction.key("github", "same-line-nb-2")

    assert {:ok, direct2} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key2,
               "request_id" => "same-line-nb-2",
               "account_id" => "github",
               "thread_id" => "same-line-nb-2",
               "message_id" => "m2",
               "subject" => "PR #43",
               "text" =>
                 "Review PR #43 — see [Notebook.md](comma:system-file/Comma/Notebook.md) for context.",
               "direct_home" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" =>
                       "Review PR #43 — see [Notebook.md](comma:system-file/Comma/Notebook.md) for context."
                   }
                 ],
                 "reason" => "Urgent"
               }
             })

    assert {:ok, job2} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key2,
               direct2,
               "same-line-nb-2",
               delay_seconds: 0,
               ignore_presence: true
             )

    assert :ok = ProactiveUnreadFallback.perform(job2)
    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => sent2}})
    assert sent2 =~ "Review PR #43"
    refute sent2 =~ "Notebook.md"

    # Case 3: Multi-line mixed prose carrying inline Notebook link on line 2 MUST keep line 2 prose.
    key3 = MailInteraction.key("github", "multi-line-nb-3")

    mixed_text =
      "发布提醒\n请在 17 点前确认，详情见 [Notebook.md](comma:system-file/Comma/Notebook.md) 的第二项。"

    assert {:ok, direct3} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key3,
               "request_id" => "multi-line-nb-3",
               "account_id" => "github",
               "thread_id" => "multi-line-nb-3",
               "message_id" => "m3",
               "subject" => "PR #44",
               "text" => mixed_text,
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => mixed_text}],
                 "reason" => "Urgent"
               }
             })

    assert {:ok, job3} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key3,
               direct3,
               "multi-line-nb-3",
               delay_seconds: 0,
               ignore_presence: true
             )

    assert :ok = ProactiveUnreadFallback.perform(job3)
    settle_receive({:telegram_sent, %{"chat_id" => "42001", "text" => sent3}})
    assert sent3 =~ "发布提醒"
    assert sent3 =~ "请在 17 点前确认"
    assert sent3 =~ "的第二项"
    refute sent3 =~ "Notebook.md"
  end

  test "direct_home pre-reserve content & clean-state guards reject without mutating entries and renotify is idempotent",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]

    # 1) Invalid agent text marker (standalone {comma:task/...}) rejects BEFORE reserve.
    key_bad = MailInteraction.key("slack", "bad-marker-1")

    assert {:error, :direct_home_invalid_content} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key_bad,
               "request_id" => "req-bad-marker-1",
               "account_id" => "slack",
               "thread_id" => "bad-marker-1",
               "message_id" => "m1",
               "subject" => "Bad marker",
               "text" => "See task\n{comma:task/cnv1_abc}",
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => "See task\n{comma:task/cnv1_abc}"}],
                 "reason" => "Urgent"
               }
             })

    {:ok, conv_bad} = Conversations.get_group_conversation_record(group, c.home)
    assert is_nil(MailInteraction.raw_entry(conv_bad, key_bad))

    # 2) Atomic clean-state guard rejects when continues target transitioned to handled.
    key_prev = MailInteraction.key("slack", "prev-handled-1")

    assert {:ok, prev} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key_prev,
               "request_id" => "req-prev-1",
               "account_id" => "slack",
               "thread_id" => "prev-handled-1",
               "message_id" => "m1",
               "subject" => "Prev",
               "text" => "Prev direct",
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => "Prev direct"}],
                 "reason" => "Urgent"
               }
             })

    # Re-calling notify on the same already-direct-notified generation is idempotent.
    assert {:ok, renotified} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_prev,
               "generation" => prev["generation"],
               "request_id" => "renotify-direct-same-gen",
               "reason" => "Duplicate notify"
             })

    assert %{"decision" => "notify", "decided_at" => decided_at} = prev["decision"]
    assert is_integer(decided_at)
    assert renotified["generation"] == prev["generation"]
    assert renotified["decision"] == prev["decision"]

    # Mark prev handled, then require_clean_state rejects a continues direct_home without writing an entry.
    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "handled",
               "key" => key_prev,
               "generation" => prev["generation"],
               "request_id" => "handle-prev-1"
             })

    key_cont = MailInteraction.key("slack", "cont-after-handled-1")

    assert {:error, :direct_home_precondition_failed} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "continues" => %{"key" => key_prev},
               "key" => key_cont,
               "request_id" => "req-cont-1",
               "account_id" => "slack",
               "thread_id" => "cont-after-handled-1",
               "message_id" => "m2",
               "subject" => "Followup",
               "text" => "Followup direct",
               "direct_home" => %{
                 "require_clean_state" => true,
                 "content" => [%{"type" => "text", "text" => "Followup direct"}],
                 "reason" => "Urgent"
               }
             })

    {:ok, conv_after_cont} = Conversations.get_group_conversation_record(group, c.home)
    assert is_nil(MailInteraction.raw_entry(conv_after_cont, key_cont))
  end

  test "replaying a legacy pending Router present clears stale home_message_id from prior direct generation",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key = MailInteraction.key("slack", "legacy-pending-clear-1")

    assert {:ok, gen1} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key,
               "request_id" => "legacy-pending-gen-1",
               "account_id" => "slack",
               "thread_id" => "legacy-pending-clear-1",
               "message_id" => "v1",
               "subject" => "Legacy Pending",
               "text" => "Direct Gen 1",
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => "Direct Gen 1"}],
                 "reason" => "Urgent"
               }
             })

    assert is_binary(gen1["home_message_id"])

    # Simulate an older release having reserved Gen 2 Router present while leaving Gen 1's
    # home_message_id in the entry's pending snapshot, then crashing before finalize.
    {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
    raw_entry = MailInteraction.raw_entry(conv, key)

    pending_cmd = %{
      "action" => "present",
      "automatic" => true,
      "pool" => "reserve",
      "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
      "key" => key,
      "generation" => gen1["generation"],
      "request_id" => "legacy-pending-gen-2",
      "account_id" => "slack",
      "thread_id" => "legacy-pending-clear-1",
      "message_id" => "v2",
      "subject" => "Legacy Pending v2",
      "text" => "Router Gen 2"
    }

    legacy_entry =
      raw_entry
      |> Map.put("generation", gen1["generation"] + 1)
      |> Map.put("request_id", "legacy-pending-gen-2")
      |> Map.put("message_id", "v2")
      |> Map.put("decision", nil)
      |> Map.put("pending", %{"command" => pending_cmd})

    existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

    assert {:ok, _} =
             ConversationServer.update_group_conversation_metadata_key(
               group,
               c.home,
               "mail_interactions",
               Map.put(existing, key, legacy_entry)
             )

    assert {:ok, resumed} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "resume",
               "key" => key,
               "generation" => gen1["generation"] + 1,
               "request_id" => "resume-legacy-pending-gen-2"
             })

    assert is_nil(resumed["home_message_id"])
  end

  test "mixed direct_home gen 1 -> Router gen 2 clears home_message_id and sibling direct_home bounds Router scan",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key_mixed = MailInteraction.key("slack", "mixed-gen-rt-1")

    assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

    # Gen 1 delivered via direct_home.
    assert {:ok, gen1} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key_mixed,
               "request_id" => "mixed-gen-1",
               "account_id" => "slack",
               "thread_id" => "mixed-gen-rt-1",
               "message_id" => "v1",
               "subject" => "Mixed Gen",
               "text" => "Gen 1 direct body",
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => "Gen 1 direct body"}],
                 "reason" => "Urgent"
               }
             })

    assert is_binary(gen1["home_message_id"])

    # Gen 2 escalates to Router handoff: stale home_message_id MUST be cleared.
    assert {:ok, gen2} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
               "key" => key_mixed,
               "generation" => gen1["generation"],
               "request_id" => "mixed-gen-2",
               "account_id" => "slack",
               "thread_id" => "mixed-gen-rt-1",
               "message_id" => "v2",
               "subject" => "Mixed Gen v2",
               "text" => "Gen 2 handoff"
             })

    assert is_nil(gen2["home_message_id"])

    # Notify gen 2, then a DIFFERENT matter arrives via direct_home BEFORE Router replies to gen 2.
    assert {:ok, _} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key_mixed,
               "generation" => gen2["generation"],
               "request_id" => "notify-mixed-gen-2",
               "reason" => "Notify gen 2"
             })

    assert [job_gen2] = fallback_jobs()

    key_other = MailInteraction.key("slack", "other-direct-boundary")

    assert {:ok, _} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "reserve",
               "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Other"},
               "key" => key_other,
               "request_id" => "other-direct-boundary-1",
               "account_id" => "slack",
               "thread_id" => "other-direct-boundary",
               "message_id" => "v1",
               "subject" => "Other matter",
               "text" => "Completely different direct matter",
               "direct_home" => %{
                 "content" => [
                   %{"type" => "text", "text" => "Completely different direct matter"}
                 ],
                 "reason" => "Other"
               }
             })

    # Gen 2's fallback must NOT misattribute the sibling direct_home message OR Gen 1's message.
    assert :ok = ProactiveUnreadFallback.perform(job_gen2)
    settle_refute_receive({:telegram_sent, _})
  end

  test "direct_home unread fallback deduplicates by home_message_id across link_task and renotify",
       c do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key = MailInteraction.key("slack", "direct-dedup-link-1")

    assert {:ok, direct_entry} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => true,
               "pool" => "ordinary",
               "assessment" => %{"role" => "act", "reversible" => true},
               "key" => key,
               "request_id" => "req-direct-dedup-1",
               "account_id" => "slack",
               "thread_id" => "direct-dedup-link-1",
               "message_id" => "m1",
               "subject" => "Dedup across link_task",
               "text" => "Please confirm deploy",
               "direct_home" => %{
                 "content" => [%{"type" => "text", "text" => "Please confirm deploy"}],
                 "reason" => "Direct deploy notice"
               }
             })

    home_msg_id = direct_entry["home_message_id"]
    assert is_binary(home_msg_id) and home_msg_id != ""

    assert {:ok, first_job} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key,
               direct_entry,
               "req-direct-dedup-1",
               present?: true
             )

    assert first_job.args["notify_request_id"] == "direct:" <> home_msg_id

    # Same-generation link_task overwrites entry["request_id"], then a redundant notify runs.
    assert {:ok, linked_entry} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "link_task",
               "key" => key,
               "generation" => direct_entry["generation"],
               "request_id" => "req-link-task-overwrite-1",
               "task_id" => "tsk_dedup_1"
             })

    assert linked_entry["request_id"] == "req-link-task-overwrite-1"

    assert {:ok, _notified} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key,
               "generation" => direct_entry["generation"],
               "request_id" => "req-renotify-different-1",
               "reason" => "Redundant notify after link_task"
             })

    assert {:ok, _second_job} =
             ProactiveUnreadFallback.maybe_enqueue(
               c.workspace,
               c.user["id"],
               c.home,
               key,
               linked_entry,
               "req-renotify-different-2",
               present?: true
             )

    assert length(fallback_jobs()) == 1
  end

  test "formats inline Markdown links cleanly for plain-text providers (iMessage/LINE) and omits boundary-crossing links whole",
       c do
    md =
      "[PR #871](https://github.com/AFK-surf/zan/pull/871) fixed the crash reported in [#farview](https://afk-ai.slack.com/archives/C123/p456)."

    assert ProactiveUnreadFallback.format_for_provider(md, "telegram") == md
    assert ProactiveUnreadFallback.format_for_provider(md, "wechat") == md

    for plain <- ~w(imessage line) do
      formatted = ProactiveUnreadFallback.format_for_provider(md, plain)

      assert formatted ==
               "PR #871 (https://github.com/AFK-surf/zan/pull/871) fixed the crash reported in #farview (https://afk-ai.slack.com/archives/C123/p456)."
    end

    # Escaped brackets & symmetric parenthesized URLs emitted by Proactive.link/2 convert cleanly.
    escaped_md = CommaWeb.Proactive.link("[P2] Billing", "https://example.com/a(b)c")
    assert escaped_md == "[\\[P2\\] Billing](https://example.com/a%28b%29c)"

    for plain <- ~w(imessage line) do
      assert ProactiveUnreadFallback.format_and_bound(escaped_md, plain) ==
               "[P2] Billing (https://example.com/a%28b%29c)"
    end

    # Bare URL with paired parentheses crossing the 4,000-char limit is omitted whole on both rich and plain channels.
    bare_paren_prefix = String.duplicate("甲", 3_980)
    bare_paren_input = "#{bare_paren_prefix} https://e.test/a(b)c"
    assert String.length(bare_paren_input) == 4_001

    for provider <- ~w(telegram imessage line) do
      bounded = ProactiveUnreadFallback.format_and_bound(bare_paren_input, provider)
      assert bounded == bare_paren_prefix <> "…"
      refute bounded =~ "https://"
      refute bounded =~ "(b"
    end

    # Plain-text provider (iMessage/LINE): 3700 CJK chars + space + 400-char URL omits the whole link.
    long_cjk = String.duplicate("甲", 3_700)
    long_path_url = "https://e.test/" <> String.duplicate("a", 400)

    plain_bounded =
      ProactiveUnreadFallback.format_and_bound("#{long_cjk} [原文](#{long_path_url})", "imessage")

    assert plain_bounded == long_cjk <> "…"
    refute plain_bounded =~ "https://"
    refute plain_bounded =~ "原文"

    # Rich-text provider (Telegram): 3978 CJK chars + Markdown link omits the whole `[PR #871](...)` link.
    rich_prefix = String.duplicate("甲", 3_978)
    rich_md = "#{rich_prefix}[PR #871](https://github.com/AFK-surf/zan/pull/871)"
    rich_bounded = ProactiveUnreadFallback.format_and_bound(rich_md, "telegram")
    assert rich_bounded == rich_prefix <> "…"
    refute rich_bounded =~ "[PR"
    refute rich_bounded =~ "https://"

    # Exact 4000-char boundary preserves the complete link with no ellipsis.
    exact_link = "[PR #871](https://github.com/AFK-surf/zan/pull/871)"
    exact_text = String.duplicate("甲", 4_000 - String.length(exact_link)) <> exact_link
    assert String.length(exact_text) == 4_000
    assert ProactiveUnreadFallback.format_and_bound(exact_text, "telegram") == exact_text

    exact_plain_rendered = "PR #871 (https://github.com/AFK-surf/zan/pull/871)"

    exact_plain_input =
      String.duplicate("甲", 4_000 - String.length(exact_plain_rendered)) <> exact_link

    assert ProactiveUnreadFallback.format_and_bound(exact_plain_input, "imessage") ==
             String.duplicate("甲", 4_000 - String.length(exact_plain_rendered)) <>
               exact_plain_rendered

    # End-to-end deliver/2 stub dispatch sends the link-safe bounded text over the wire.
    {_key, _notify_req, _} = present_and_notify!(c, "format-bound-wire-1")
    [job] = fallback_jobs()
    _reminder = append_router_reply!(c, rich_md)
    parent = SystemsRuntime.Proc.self()

    assert :ok =
             ProactiveUnreadFallback.deliver(job.args,
               dispatch: fn _router, provider, _api, args ->
                 SystemsRuntime.Proc.send(
                   parent,
                   {:dispatched_wire, provider, args["params"]["text"]}
                 )

                 {:ok, %{"ok" => true}}
               end
             )

    assert_received {:dispatched_wire, "telegram", dispatched_text}
    assert dispatched_text == rich_prefix <> "…"
    refute dispatched_text =~ "[PR"
    refute dispatched_text =~ "https://"
  end

  defp present_and_notify!(c, thread_id, opts \\ []) do
    group = c.workspace["default_group_id"]
    router = c.workspace["router_agent_id"]
    key = MailInteraction.key("slack", thread_id)
    automatic = Keyword.get(opts, :automatic, true)
    pool = Keyword.get(opts, :pool, "reserve")

    assessment =
      Keyword.get(opts, :assessment, %{
        "role" => "act",
        "cost" => "Teammate waiting now",
        "reversible" => false,
        "code" => false,
        "signal" => false
      })

    assert {:ok, presented} =
             ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
               "action" => "present",
               "automatic" => automatic,
               "pool" => pool,
               "assessment" => assessment,
               "key" => key,
               "request_id" => "present-#{thread_id}",
               "text" => "Background handoff for #{thread_id}",
               "subject" => "Subject #{thread_id}",
               "account_id" => "slack",
               "thread_id" => thread_id,
               "message_id" => "v1",
               "source_url" => Keyword.get(opts, :url, "")
             })

    notify_req = "notify-#{thread_id}"

    assert {:ok, notified} =
             HomeMail.action(c.user, %{}, group, %{
               "action" => "notify",
               "key" => key,
               "generation" => presented["generation"],
               "request_id" => notify_req,
               "reason" => "Action needed now"
             })

    {key, notify_req, notified}
  end

  defp append_router_reply!(c, text) do
    assert {:ok, msg} =
             ConversationServer.append_group_conversation_message(
               c.workspace["default_group_id"],
               c.home,
               %{
                 "actor_type" => "agent",
                 "agent_id" => c.workspace["router_agent_id"],
                 "content" => [%{"type" => "text", "text" => text}],
                 "delivery_filter" => %{"participant_ids" => []}
               }
             )

    msg
  end

  defp fallback_jobs do
    Repo.all(
      from(j in Oban.Job,
        where: j.worker == "CommaWeb.ProactiveUnreadFallback",
        order_by: [asc: j.id]
      )
    )
  end

  defmodule FallbackLogCollector do
    def log(%{level: level, msg: msg, meta: meta}, %{parent: parent}) do
      text =
        case msg do
          {:string, chardata} -> IO.iodata_to_binary(chardata)
          {:report, report} -> inspect(report)
          {format, args} -> :io_lib.format(format, args) |> IO.iodata_to_binary()
        end

      if String.starts_with?(text, "proactive_unread_fallback provider=telegram outcome=sent") do
        SystemsRuntime.Proc.send(parent, {:fallback_log, level, text, meta})
      end

      :ok
    end
  end
end
