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
    {_key, _notify_req, _} = present_and_notify!(c, "resilience-1")
    [job] = fallback_jobs()
    _reminder = append_router_reply!(c, "Please approve the staging deploy.")

    parent = SystemsRuntime.Proc.self()

    assert :ok =
             ProactiveUnreadFallback.deliver(job.args,
               dispatch: fn _router, provider, _api, args ->
                 SystemsRuntime.Proc.send(parent, {:dispatched, provider, args["params"]["text"]})
                 {:error, "simulated failure"}
               end
             )

    assert_received {:dispatched, "telegram", "Please approve the staging deploy."}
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

    # 3. Same-batch silent B after A already replied must not steal A's reply.
    Repo.delete_all(from(j in Oban.Job, where: j.queue == "comma_external"))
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
               "source_url" => ""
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
end
