defmodule SalixIM.MailInteractionTest do
  use SystemsClock.Case, async: true

  alias SalixIM.MailInteraction

  @owner "user-1"
  @minute 60 * 1000

  # A reserve request carries an assessment that earns it: the owner must
  # act on a cost due within the hour.
  defp present(conversation, thread, urgency, now, pool \\ nil) do
    run(conversation, now, %{
      "action" => "present",
      "automatic" => true,
      "urgency" => urgency,
      "pool" => pool,
      "assessment" =>
        case pool do
          "reserve" -> due_in(now, 60 * @minute)
          "code" -> Map.put(due_in(now, 10 * @minute), "code", true)
          _ -> nil
        end,
      "key" => MailInteraction.key("internal", thread),
      "request_id" => "check:" <> thread,
      "account_id" => "internal",
      "thread_id" => thread,
      "message_id" => "m1",
      "text" => "Review " <> thread
    })
  end

  defp due_in(now, ms, reversible \\ true) do
    %{
      "role" => "act",
      "cost" => "The owner's account stays at risk",
      "due" => (now + ms) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "reversible" => reversible
    }
  end

  defp decide(conversation, thread, action, request, now) do
    key = MailInteraction.key("internal", thread)
    value = MailInteraction.entries(conversation)[key]

    run(conversation, now, %{
      "action" => action,
      "key" => key,
      "generation" => value["generation"],
      "request_id" => request
    })
  end

  # Reserves one command, then settles its pending effect as the actor does.
  defp run(conversation, now, command) do
    case MailInteraction.reserve(conversation, @owner, command, now, "t") do
      %{} = reserved ->
        entry = MailInteraction.entries(reserved)[command["key"]]
        MailInteraction.commit(reserved, command["key"], Map.delete(entry, "pending"), "t")

      error ->
        error
    end
  end

  test "handoffs spend only their daily cap and quiet decisions spend no notification" do
    now = 1_000_000_000
    conversation = %{"metadata" => %{}}

    conversation = present(conversation, "a", "high", now)
    assert {:open, 15} = MailInteraction.automatic_budget(conversation, @owner, now)

    # While "a" is in-flight, a second spaced ordinary handoff is rejected without spending handoff cap.
    assert {:error, :proactive_notification_budget_exhausted} =
             present(conversation, "b", "high", now + 1)

    assert {:open, 15} = MailInteraction.automatic_budget(conversation, @owner, now + 1)

    conversation = decide(conversation, "a", "quiet", "d1", now + 2)
    assert {:open, 8} = MailInteraction.notification_budget(conversation, @owner, now + 2)

    # Quiet releases the in-flight slot immediately so "b" can hand off right away.
    conversation = present(conversation, "b", "high", now + 3)
    assert {:open, 14} = MailInteraction.automatic_budget(conversation, @owner, now + 3)

    assert %{"state" => "quiet", "decision" => %{"decision" => "quiet", "decided_at" => decided}} =
             MailInteraction.entries(conversation)[MailInteraction.key("internal", "a")]

    assert decided == now + 2
  end

  test "a retried notify on one observation spends once; a new observation may notify again" do
    now = 1_000_000_000
    conversation = present(%{"metadata" => %{}}, "a", "critical", now, "reserve")
    conversation = decide(conversation, "a", "notify", "d-1", now)

    # The retry has a new request_id but the same generation and observation.
    assert decide(conversation, "a", "notify", "d-2", now + 1) == conversation
    assert [_] = conversation["metadata"]["proactive"][@owner]["reserve_notified_at"]
    refute Map.has_key?(conversation["metadata"]["proactive"][@owner], "notified_at")

    conversation = decide(conversation, "a", "track", "t-2", now + 2)
    conversation = decide(conversation, "a", "notify", "d-3", now + 3)
    assert [_, _] = conversation["metadata"]["proactive"][@owner]["reserve_notified_at"]
  end

  test "ordinary notifications are spaced 10m and capped 8/24h; reserve spends its own independent 4/24h pool" do
    now = 1_000_000_000
    conversation = %{"metadata" => %{}}

    conversation = present(conversation, "a", "critical", now, "ordinary")
    conversation = decide(conversation, "a", "notify", "d-a", now)
    assert {:closed, next_at} = MailInteraction.notification_budget(conversation, @owner, now)
    assert next_at == now + 10 * @minute

    # A critical label alone waits for ordinary spacing at handoff admission.
    assert {:error, :proactive_notification_budget_exhausted} =
             present(conversation, "g", "critical", now + @minute, "ordinary")

    # Even if an ordinary matter was presented after an earlier in-flight TTL lapsed before notify,
    # notify itself still enforces the persisted spacing.
    conv_two = present(%{"metadata" => %{}}, "p1", "critical", now, "ordinary")
    conv_two = present(conv_two, "p2", "critical", now + 2 * @minute, "ordinary")
    conv_two = decide(conv_two, "p1", "notify", "d-p1", now + 2 * @minute)

    assert {:error, :proactive_notification_budget_exhausted} =
             decide(conv_two, "p2", "notify", "d-p2", now + 3 * @minute)

    # Reserve-eligible matters spend their own independent 4/24h pool with zero spacing
    # without consuming ordinary quota or triggering ordinary spacing.
    conversation =
      Enum.reduce(1..4, conversation, fn i, acc ->
        thread = "r#{i}"

        acc
        |> present(thread, "critical", now + @minute, "reserve")
        |> decide(thread, "notify", "d-" <> thread, now + @minute)
      end)

    assert {:closed, _} =
             MailInteraction.notification_budget(conversation, @owner, now + 2 * @minute, true)

    assert {:error, :proactive_notification_budget_exhausted} =
             present(conversation, "r5", "critical", now + 2 * @minute, "reserve")

    # Ordinary still has 7 remaining notifications after the 10m spacing elapses.
    assert {:open, 7} =
             MailInteraction.notification_budget(conversation, @owner, now + 10 * @minute)

    conversation =
      Enum.reduce(2..8, conversation, fn i, acc ->
        t = now + (i - 1) * 10 * @minute
        thread = "o#{i}"

        acc
        |> present(thread, "high", t, "ordinary")
        |> decide(thread, "notify", "d-" <> thread, t)
      end)

    assert {:closed, _} =
             MailInteraction.notification_budget(conversation, @owner, now + 80 * @minute)

    assert {:error, :proactive_notification_budget_exhausted} =
             present(conversation, "h", "critical", now + 80 * @minute, "ordinary")

    assert %{"notified_at" => ordinary, "reserve_notified_at" => reserve} =
             conversation["metadata"]["proactive"][@owner]

    assert {length(ordinary), length(reserve)} == {8, 4}

    assert {:open, 1} =
             MailInteraction.notification_budget(conversation, @owner, now + 24 * 60 * @minute)
  end

  test "reserve spends directly into reserve timestamps even when ordinary pools are open" do
    now = 1_000_000_000
    ordinary_handoffs = [now - @minute]
    ordinary_notifications = [now - 20 * @minute]

    history = %{
      "sent_at" => ordinary_handoffs,
      "notified_at" => ordinary_notifications,
      "reserve_sent_at" => [now - @minute],
      "reserve_notified_at" => [now - @minute]
    }

    conversation = %{"metadata" => %{"proactive" => %{@owner => history}}}
    assert {:open, 15} = MailInteraction.automatic_budget(conversation, @owner, now)
    assert {:open, 7} = MailInteraction.notification_budget(conversation, @owner, now)
    assert {:open, 5} = MailInteraction.automatic_budget(conversation, @owner, now, true)
    assert {:open, 3} = MailInteraction.notification_budget(conversation, @owner, now, true)

    conversation = present(conversation, "reserve", "critical", now, "reserve")
    conversation = decide(conversation, "reserve", "notify", "notify-reserve", now + 1)

    assert conversation["metadata"]["proactive"][@owner] == %{
             "sent_at" => ordinary_handoffs,
             "notified_at" => ordinary_notifications,
             "reserve_sent_at" => [now, now - @minute],
             "reserve_notified_at" => [now + 1, now - @minute]
           }
  end

  test "the reserve goes by the cost, its time and whether it can be undone, not by the label" do
    now = 1_000_000_000
    day = 24 * 60 * @minute
    eligible? = &MailInteraction.reserve_eligible?(&1, now)

    assert eligible?.(due_in(now, 2 * 60 * @minute))
    assert eligible?.(due_in(now, 6 * 60 * @minute))
    # Reversible costs qualify only for tight deadlines (within 6h ahead or 2h overdue).
    assert eligible?.(due_in(now, 0))
    assert eligible?.(due_in(now, -2 * 60 * @minute + @minute))
    refute eligible?.(due_in(now, -3 * 60 * @minute))
    refute eligible?.(due_in(now, 8 * 60 * @minute))
    refute eligible?.(due_in(now, 2 * day))
    # A cost that cannot be undone waits less: 24h overdue to three days ahead, or
    # no time at all, such as a sign-in the owner may not recognize.
    assert eligible?.(due_in(now, -day + @minute, false))
    assert eligible?.(due_in(now, 2 * day, false))
    assert eligible?.(%{due_in(now, 0, false) | "due" => nil})
    # A meeting a week ahead that cannot be repeated is not urgent yet.
    refute eligible?.(due_in(now, 7 * day, false))
    # A reversible cost with no time can wait for the briefing.
    refute eligible?.(%{due_in(now, 0) | "due" => nil})
    # No cost, or not the owner's move.
    refute eligible?.(%{due_in(now, 0) | "cost" => ""})
    refute eligible?.(%{due_in(now, 0) | "role" => "waiting"})
  end

  test "spent ordinary handoffs leave the reserve to eligible matters" do
    now = 1_000_000_000

    conversation =
      Enum.reduce(1..16, %{"metadata" => %{}}, fn i, acc ->
        acc
        |> present("o#{i}", "high", now + i)
        |> decide("o#{i}", "quiet", "q-o#{i}", now + i)
      end)

    assert {:closed, opens} = MailInteraction.automatic_budget(conversation, @owner, now + 30)
    assert opens == now + 1 + 24 * 60 * @minute

    # An ordinary matter, however rated, waits for the ordinary pool.
    assert {:error, :proactive_budget_exhausted} =
             present(conversation, "late", "critical", now + 30, "ordinary")

    # A caller's reserve request without an assessment that earns it is an
    # ordinary handoff.
    assert {:error, :proactive_budget_exhausted} =
             run(conversation, now + 30, %{
               "action" => "present",
               "automatic" => true,
               "urgency" => "critical",
               "pool" => "reserve",
               "assessment" => %{due_in(now, 7 * 24 * 60 * @minute) | "reversible" => false},
               "key" => MailInteraction.key("internal", "meeting"),
               "request_id" => "check:meeting",
               "account_id" => "internal",
               "thread_id" => "meeting",
               "message_id" => "m1",
               "text" => "Meeting next week"
             })

    conversation =
      Enum.reduce(1..6, conversation, fn i, acc ->
        acc
        |> present("r#{i}", "critical", now + 40 + i, "reserve")
        |> decide("r#{i}", "quiet", "q-r#{i}", now + 40 + i)
      end)

    assert {:error, :proactive_budget_exhausted} =
             present(conversation, "r7", "critical", now + 50, "reserve")

    assert %{"sent_at" => ordinary, "reserve_sent_at" => reserve} =
             conversation["metadata"]["proactive"][@owner]

    assert {length(ordinary), length(reserve)} == {16, 6}
  end

  test "codes spend their own pool and leave the others to other matters" do
    now = 1_000_000_000
    codes = Enum.map(1..6, &"code#{&1}")

    conversation =
      Enum.reduce(codes, %{"metadata" => %{}}, fn thread, acc ->
        present(acc, thread, "high", now, "code")
      end)

    # Codes skip the spacing, one after another.
    conversation =
      Enum.reduce(codes, conversation, fn thread, acc ->
        decide(acc, thread, "notify", "d-" <> thread, now + 1)
      end)

    assert {:closed, _} = MailInteraction.code_budget(conversation, @owner, :handoff, now + 2)

    assert {:closed, _} =
             MailInteraction.code_budget(conversation, @owner, :notification, now + 2)

    assert {:error, :proactive_budget_exhausted} =
             present(conversation, "code7", "high", now + 2, "code")

    # The ordinary pools and the reserve stay whole.
    assert {:open, 16} = MailInteraction.automatic_budget(conversation, @owner, now + 2)
    assert {:open, 8} = MailInteraction.notification_budget(conversation, @owner, now + 2)

    assert {:open, 4} =
             MailInteraction.reserve_budget(conversation, @owner, :notification, now + 2)

    # A caller's code pool without an assessment that says code is ordinary.
    conversation =
      run(conversation, now + 3, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "pool" => "code",
        "assessment" => due_in(now, 10 * @minute),
        "key" => MailInteraction.key("internal", "alert"),
        "request_id" => "check:alert",
        "account_id" => "internal",
        "thread_id" => "alert",
        "message_id" => "m1",
        "text" => "Sign-in alert"
      })

    assert {:open, 15} = MailInteraction.automatic_budget(conversation, @owner, now + 3)
  end

  test "agent and agent_code pools isolate station_task and task matters from passive inbox and OTP code pools" do
    now = 1_000_000_000

    present_agent = fn conv, account, thread, pool, assessment, at, message_id ->
      key = MailInteraction.key(account, thread)
      current = MailInteraction.entries(conv)[key]

      command = %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "pool" => pool,
        "assessment" => assessment,
        "key" => key,
        "request_id" => "agent:" <> account <> ":" <> thread <> ":" <> message_id,
        "account_id" => account,
        "thread_id" => thread,
        "message_id" => message_id,
        "text" => "Agent stop " <> thread <> " " <> message_id
      }

      command =
        if is_map(current),
          do: Map.put(command, "generation", current["generation"]),
          else: command

      run(conv, at, command)
    end

    notify_agent = fn conv, account, thread, req, at ->
      key = MailInteraction.key(account, thread)
      value = MailInteraction.entries(conv)[key]

      run(conv, at, %{
        "action" => "notify",
        "key" => key,
        "generation" => value["generation"],
        "request_id" => req
      })
    end

    # Exhaust ordinary passive inbox handoffs and email OTP codes first.
    conversation =
      Enum.reduce(1..16, %{"metadata" => %{}}, fn i, acc ->
        acc
        |> present("inbox-#{i}", "high", now + i)
        |> decide("inbox-#{i}", "quiet", "q-inbox-#{i}", now + i)
      end)

    conversation =
      Enum.reduce(1..6, conversation, fn i, acc ->
        present(acc, "otp-#{i}", "high", now + 20 + i, "code")
      end)

    assert {:closed, _} = MailInteraction.automatic_budget(conversation, @owner, now + 30)
    assert {:closed, _} = MailInteraction.code_budget(conversation, @owner, :handoff, now + 30)

    # Both station_task and task stops still succeed on their dedicated agent
    # pool (120 handoffs, 30 back-to-back notifications with zero spacing).
    # Reuse 30 active chat threads so in-flight count stays within the 30/day
    # notification cap while exhausting all 120 handoffs.
    conversation =
      Enum.reduce(1..120, conversation, fn i, acc ->
        account = if i == 1, do: "task", else: "station_task"
        thread = if i <= 30, do: "ag-#{i}", else: "ag-#{rem(i - 31, 29) + 2}"
        present_agent.(acc, account, thread, "agent", nil, now + 30 + i, "m-#{i}")
      end)

    assert {:closed, _} = MailInteraction.agent_budget(conversation, @owner, :handoff, now + 180)

    assert {:error, :proactive_budget_exhausted} =
             present_agent.(
               conversation,
               "station_task",
               "ag-121",
               "agent",
               nil,
               now + 180,
               "m1"
             )

    # Back-to-back notifications succeed without the 30-minute passive spacing
    # up to the 30/day cap.
    conversation =
      Enum.reduce(1..30, conversation, fn i, acc ->
        account = if i == 1, do: "task", else: "station_task"
        notify_agent.(acc, account, "ag-#{i}", "n-ag-#{i}", now + 190)
      end)

    assert {:closed, _} =
             MailInteraction.agent_budget(conversation, @owner, :notification, now + 191)

    ag2_key = MailInteraction.key("station_task", "ag-2")
    ag2_gen = MailInteraction.entries(conversation)[ag2_key]["generation"]

    conversation =
      run(conversation, now + 191, %{
        "action" => "track",
        "key" => ag2_key,
        "generation" => ag2_gen,
        "request_id" => "track-ag-2"
      })

    assert {:error, :proactive_notification_budget_exhausted} =
             notify_agent.(conversation, "station_task", "ag-2", "n-ag-31", now + 192)

    # Passive notification pool remains untouched at 8/8.
    assert {:open, 8} = MailInteraction.notification_budget(conversation, @owner, now + 191)

    # Expiring interactive agent cards still break through via agent_code even
    # when ordinary, email code, and agent pools are all exhausted.
    code_assessment = Map.put(due_in(now, 10 * @minute), "code", true)

    conversation =
      present_agent.(
        conversation,
        "station_task",
        "login-1",
        "agent_code",
        code_assessment,
        now + 195,
        "m1"
      )

    conversation =
      notify_agent.(conversation, "station_task", "login-1", "n-login-1", now + 196)

    assert {:open, 39} =
             MailInteraction.agent_code_budget(conversation, @owner, :handoff, now + 197)

    assert {:open, 39} =
             MailInteraction.agent_code_budget(conversation, @owner, :notification, now + 197)

    # A non-agent account cannot claim agent or agent_code pools; it falls back
    # to the exhausted ordinary pool.
    assert {:error, :proactive_budget_exhausted} =
             present_agent.(
               conversation,
               "internal",
               "spoof-agent",
               "agent",
               nil,
               now + 198,
               "m1"
             )

    assert {:error, :proactive_budget_exhausted} =
             present_agent.(
               conversation,
               "internal",
               "spoof-code",
               "agent_code",
               code_assessment,
               now + 198,
               "m1"
             )

    # A station_task requesting agent_code without assessment.code == true also
    # falls back to the ordinary pool instead of spending agent_code.
    assert {:error, :proactive_budget_exhausted} =
             present_agent.(
               conversation,
               "station_task",
               "no-code-flag",
               "agent_code",
               due_in(now, 10 * @minute),
               now + 199,
               "m1"
             )
  end

  test "a full store drops the oldest settled matter for a new one and never a followed one" do
    now = 1_000_000_000

    value = fn thread, state, changed ->
      %{
        "owner_id" => @owner,
        "account_id" => "internal",
        "thread_id" => thread,
        "state" => state,
        "generation" => 1,
        "changed_at" => changed
      }
    end

    # 127 followed matters and one handled matter, the oldest of all.
    full =
      for(
        i <- 1..127,
        into: %{},
        do: {MailInteraction.key("internal", "t#{i}"), value.("t#{i}", "active", now + i)}
      )
      |> Map.put(MailInteraction.key("internal", "done"), value.("done", "handled", now))

    conversation =
      present(%{"metadata" => %{"mail_interactions" => full}}, "new", "high", now + 500)

    entries = MailInteraction.entries(conversation)

    assert map_size(entries) == 128
    assert Map.has_key?(entries, MailInteraction.key("internal", "new"))
    refute Map.has_key?(entries, MailInteraction.key("internal", "done"))

    # With only followed matters, nothing is dropped and the new matter fails.
    followed =
      Map.put(full, MailInteraction.key("internal", "done"), value.("done", "active", now))

    assert {:error, :mail_tracking_capacity} =
             present(
               %{"metadata" => %{"mail_interactions" => followed}},
               "new",
               "high",
               now + 500
             )
  end

  test "stillfail notification level defaults to action_needed, filters kinds monotonically, and persists independently of enabled" do
    conversation = %{"metadata" => %{}}
    assert MailInteraction.stillfail_notification_level(conversation, @owner) == "action_needed"

    refute MailInteraction.stillfail_notification_allows?("off", "need")
    refute MailInteraction.stillfail_notification_allows?("off", "failed")
    refute MailInteraction.stillfail_notification_allows?("off", "done")

    assert MailInteraction.stillfail_notification_allows?("action_needed", "need")
    refute MailInteraction.stillfail_notification_allows?("action_needed", "failed")
    refute MailInteraction.stillfail_notification_allows?("action_needed", "done")

    assert MailInteraction.stillfail_notification_allows?("issues", "need")
    assert MailInteraction.stillfail_notification_allows?("issues", "failed")
    refute MailInteraction.stillfail_notification_allows?("issues", "done")

    assert MailInteraction.stillfail_notification_allows?("all", "need")
    assert MailInteraction.stillfail_notification_allows?("all", "failed")
    assert MailInteraction.stillfail_notification_allows?("all", "done")

    updated =
      MailInteraction.configure_stillfail_notifications(
        conversation,
        @owner,
        "issues",
        "req-1",
        "t1"
      )

    assert MailInteraction.stillfail_notification_level(updated, @owner) == "issues"
    assert MailInteraction.enabled?(updated, @owner)

    # Idempotent replay with same request_id succeeds; conflicting level is rejected.
    assert updated ==
             MailInteraction.configure_stillfail_notifications(
               updated,
               @owner,
               "issues",
               "req-1",
               "t2"
             )

    assert {:error, :mail_request_conflict} =
             MailInteraction.configure_stillfail_notifications(
               updated,
               @owner,
               "all",
               "req-1",
               "t2"
             )

    assert {:error, :invalid_proactive_settings} =
             MailInteraction.configure_stillfail_notifications(
               updated,
               @owner,
               "bogus",
               "req-2",
               "t2"
             )

    # Toggling enabled preserves stillfail_notification_level and uses its own request_id.
    toggled = MailInteraction.configure(updated, @owner, false, "req-1", "t3")
    refute MailInteraction.enabled?(toggled, @owner)
    assert MailInteraction.stillfail_notification_level(toggled, @owner) == "issues"
  end

  test "signals spend their own strict pool (2/24h, 2h spacing), never touch reserve or ordinary pools" do
    now = 1_000_000_000
    hour = 60 * @minute

    signal_present = fn conv, thread, at ->
      run(conv, at, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "normal",
        "pool" => "signal",
        "assessment" => %{
          "role" => "reference",
          "link" => "portrait",
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "signal" => true
        },
        "key" => MailInteraction.key("internal", thread),
        "request_id" => "check:" <> thread,
        "account_id" => "internal",
        "thread_id" => thread,
        "message_id" => "m1",
        "text" => "Signal " <> thread
      })
    end

    # A signal never qualifies for the emergency reserve even if given a cost/due.
    refute MailInteraction.reserve_eligible?(Map.put(due_in(now, @minute), "signal", true), now)

    conv = %{"metadata" => %{}}
    conv = signal_present.(conv, "sig1", now)

    # A second signal while sig1 is still in-flight is rejected without burning signal_sent_at.
    assert {:error, :proactive_notification_budget_exhausted} =
             signal_present.(conv, "sig-race", now + 1)

    assert {:open, 3} = MailInteraction.signal_budget(conv, @owner, :handoff, now + 1)

    # Two quiet signal handoffs release in-flight slots and count toward the 4/24h handoff cap.
    conv = decide(conv, "sig1", "quiet", "q-sig1", now + 2)
    conv = signal_present.(conv, "sig2", now + 3)
    conv = decide(conv, "sig2", "quiet", "q-sig2", now + 4)

    # Notification 1 succeeds; a second signal handoff within 2 hours is blocked by spacing.
    conv = signal_present.(conv, "sig3", now + 5)
    conv = decide(conv, "sig3", "notify", "d-sig3", now + 10)

    assert {:closed, next_at} =
             MailInteraction.signal_budget(conv, @owner, :notification, now + 10)

    assert next_at == now + 10 + 2 * hour

    assert {:error, :proactive_notification_budget_exhausted} =
             signal_present.(conv, "sig-early", now + hour)

    # After 2 hours, handoff 4 & notification 2 succeed; handoff 5 is capped for 24h.
    conv = signal_present.(conv, "sig4", now + 10 + 2 * hour)

    assert {:closed, _} =
             MailInteraction.signal_budget(conv, @owner, :handoff, now + 11 + 2 * hour)

    assert {:error, :proactive_budget_exhausted} =
             signal_present.(conv, "sig5", now + 11 + 2 * hour)

    assert {:open, 16} = MailInteraction.automatic_budget(conv, @owner, now + 11 + 2 * hour)

    conv = decide(conv, "sig4", "notify", "d-sig4", now + 12 + 2 * hour)

    assert {:closed, _} =
             MailInteraction.signal_budget(conv, @owner, :notification, now + 10 + 5 * hour)

    # Ordinary and reserve notification pools stay completely untouched.
    assert {:open, 8} = MailInteraction.notification_budget(conv, @owner, now + 10 + 5 * hour)

    assert {:open, 4} =
             MailInteraction.reserve_budget(conv, @owner, :notification, now + 10 + 5 * hour)

    # A caller claiming pool "signal" without assessment.signal == true spends ordinary, not signal.
    spoofed =
      run(conv, now + 10 + 5 * hour, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "normal",
        "pool" => "signal",
        "assessment" => %{"role" => "act", "cost" => "x"},
        "key" => MailInteraction.key("internal", "spoof"),
        "request_id" => "check:spoof",
        "account_id" => "internal",
        "thread_id" => "spoof",
        "message_id" => "m1",
        "text" => "Spoof"
      })

    assert {:open, 15} = MailInteraction.automatic_budget(spoofed, @owner, now + 10 + 5 * hour)
  end

  test "prep pool isolates pre-meeting briefs (12 handoffs, 8 notifications, zero spacing) from signal and ordinary pools" do
    now = 1_000_000_000
    hour = 60 * @minute

    prep_present = fn conv, thread, at ->
      run(conv, at, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "normal",
        "pool" => "prep",
        "assessment" => %{
          "role" => "reference",
          "link" => "portrait",
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "signal" => true,
          "prep" => true
        },
        "key" => MailInteraction.key("internal", thread),
        "request_id" => "check:" <> thread,
        "account_id" => "internal",
        "thread_id" => thread,
        "message_id" => "m1",
        "text" => "Meeting prep " <> thread
      })
    end

    # A prep assessment never qualifies for emergency reserve.
    refute MailInteraction.reserve_eligible?(Map.put(due_in(now, @minute), "prep", true), now)

    # Exhaust signal (2/24h) and ordinary (8/24h) notifications first.
    conv = %{
      "metadata" => %{
        "proactive" => %{
          @owner => %{
            "signal_notified_at" => [now - 5 * @minute, now - 3 * hour],
            "notified_at" => List.duplicate(now - 5 * @minute, 8)
          }
        }
      }
    }

    assert {:closed, _} = MailInteraction.signal_budget(conv, @owner, :notification, now)
    assert {:closed, _} = MailInteraction.notification_budget(conv, @owner, now)

    # Back-to-back pre-meeting briefs succeed with zero spacing up to 8 notifications.
    conv =
      Enum.reduce(1..8, conv, fn i, acc ->
        acc
        |> prep_present.("prep-#{i}", now + i)
        |> decide("prep-#{i}", "notify", "d-prep-#{i}", now + i)
      end)

    assert {:closed, _} = MailInteraction.prep_budget(conv, @owner, :notification, now + 10)
    assert {:open, 4} = MailInteraction.prep_budget(conv, @owner, :handoff, now + 10)

    # 9th prep handoff is rejected atomically by notification cap without spending prep_sent_at.
    assert {:error, :proactive_notification_budget_exhausted} =
             prep_present.(conv, "prep-9", now + 10)

    assert {:open, 4} = MailInteraction.prep_budget(conv, @owner, :handoff, now + 10)

    # Spoofing pool "prep" without assessment.prep == true falls back to ordinary (closed).
    assert {:error, :proactive_notification_budget_exhausted} =
             run(conv, now + 11, %{
               "action" => "present",
               "automatic" => true,
               "urgency" => "normal",
               "pool" => "prep",
               "assessment" => %{"role" => "reference", "signal" => true},
               "key" => MailInteraction.key("internal", "spoof-prep"),
               "request_id" => "check:spoof-prep",
               "account_id" => "internal",
               "thread_id" => "spoof-prep",
               "message_id" => "m1",
               "text" => "Spoof"
             })
  end

  test "in-flight reservations expire after 90 seconds, release on decision, and are skipped for direct_home" do
    now = 1_000_000_000

    # In-flight ordinary handoff blocks a second ordinary handoff until TTL (90s) expires.
    conv = present(%{"metadata" => %{}}, "a", "high", now)

    assert {:closed, reopen_at} =
             MailInteraction.handoff_notification_budget(conv, @owner, :ordinary, now + 1_000)

    assert reopen_at == now + 90_000
    assert {:open, 8} = MailInteraction.notification_budget(conv, @owner, now + 1_000)

    assert {:error, :proactive_notification_budget_exhausted} =
             present(conv, "b", "high", now + 89_000)

    # Own key is excluded so a new observation on the same matter does not self-block,
    # and once 90s passes, another matter can hand off cleanly.
    assert {:open, 8} =
             MailInteraction.handoff_notification_budget(
               conv,
               @owner,
               :ordinary,
               now + 1_000,
               MailInteraction.key("internal", "a")
             )

    conv_after_ttl = present(conv, "b", "high", now + 90_000)
    assert {:open, 14} = MailInteraction.automatic_budget(conv_after_ttl, @owner, now + 90_000)

    # Direct Home automatic handoffs (already decided synchronously) do not leave an inflight slot.
    direct =
      run(%{"metadata" => %{}}, now, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "pool" => "agent",
        "direct_home" => %{"content" => [%{"type" => "text", "text" => "Done"}]},
        "key" => MailInteraction.key("station_task", "chat-1"),
        "request_id" => "direct-1",
        "account_id" => "station_task",
        "thread_id" => "chat-1",
        "message_id" => "m1",
        "text" => "Done"
      })

    refute Map.has_key?(direct["metadata"]["proactive"][@owner], "inflight")
    assert {:open, 119} = MailInteraction.agent_budget(direct, @owner, :handoff, now + 1)
    assert {:open, 30} = MailInteraction.agent_budget(direct, @owner, :notification, now + 1)

    # Non-agent direct_home (e.g. verification code) atomically spends both handoff and
    # notification budgets on its pool, records the custom decision reason, leaves no
    # in-flight slot, and enforces the 6/24h cap cleanly.
    code_conv =
      Enum.reduce(1..6, %{"metadata" => %{}}, fn i, acc ->
        run(acc, now + i * 1_000, %{
          "action" => "present",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "code",
          "assessment" => %{"role" => "act", "code" => true, "reversible" => true},
          "direct_home" => %{
            "content" => [%{"type" => "text", "text" => "Code #{i}"}],
            "reason" => "direct_verification_code"
          },
          "key" => MailInteraction.key("ca-mail", "code-#{i}"),
          "request_id" => "direct-code-#{i}",
          "account_id" => "ca-mail",
          "thread_id" => "code-#{i}",
          "message_id" => "m#{i}",
          "text" => "Code #{i}"
        })
      end)

    refute Map.has_key?(code_conv["metadata"]["proactive"][@owner], "inflight")
    assert {:closed, _} = MailInteraction.code_budget(code_conv, @owner, :handoff, now + 7_000)

    assert {:closed, _} =
             MailInteraction.code_budget(code_conv, @owner, :notification, now + 7_000)

    assert MailInteraction.entries(code_conv)[MailInteraction.key("ca-mail", "code-1")][
             "decision"
           ]["reason"] == "direct_verification_code"

    assert {:error, :proactive_budget_exhausted} =
             MailInteraction.plan(
               code_conv,
               @owner,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "pool" => "code",
                 "assessment" => %{"role" => "act", "code" => true, "reversible" => true},
                 "direct_home" => %{
                   "content" => [%{"type" => "text", "text" => "Code 7"}],
                   "reason" => "direct_verification_code"
                 },
                 "key" => MailInteraction.key("ca-mail", "code-7"),
                 "request_id" => "direct-code-7",
                 "account_id" => "ca-mail",
                 "thread_id" => "code-7",
                 "message_id" => "m7",
                 "text" => "Code 7"
               },
               now + 7_000
             )
  end

  test "last_command stores a compact digest witness while preserving replay, conflict, and legacy compatibility" do
    now = 1_000_000_000
    key = MailInteraction.key("internal", "compact-1")
    large_text = String.duplicate("Evidence line about release checklist.\n", 120)

    command = %{
      "action" => "present",
      "automatic" => false,
      "key" => key,
      "request_id" => "req-compact-1",
      "account_id" => "internal",
      "thread_id" => "compact-1",
      "message_id" => "m1",
      "text" => large_text
    }

    reserved = MailInteraction.reserve(%{"metadata" => %{}}, @owner, command, now, "t1")
    pending_entry = MailInteraction.entries(reserved)[key]

    # In-flight pending command stays verbatim for resume/retry; last_command is compact.
    assert pending_entry["pending"]["command"] == command
    assert pending_entry["last_command"]["action"] == "present"
    assert pending_entry["last_command"]["generation"] == nil
    assert pending_entry["last_command"]["request_id"] == "req-compact-1"
    assert is_binary(pending_entry["last_command"]["command_sha256"])
    refute Map.has_key?(pending_entry["last_command"], "text")

    finalized =
      MailInteraction.commit(reserved, key, Map.delete(pending_entry, "pending"), "t2", now)

    entry = MailInteraction.entries(finalized)[key]
    assert is_nil(entry["pending"])
    refute Map.has_key?(entry["last_command"], "text")

    # Exact replay with the same request_id and payload succeeds as unchanged.
    assert {:ok, :unchanged} = MailInteraction.plan(finalized, @owner, command, now + 1)

    # Reusing request_id with any altered field is still rejected as a conflict.
    assert {:error, :mail_request_conflict} =
             MailInteraction.plan(
               finalized,
               @owner,
               Map.put(command, "text", large_text <> "tampered"),
               now + 1
             )

    # Legacy entries storing the full uncompacted last_command remain replay-compatible.
    legacy_key = MailInteraction.key("internal", "legacy-1")
    legacy_cmd = Map.merge(command, %{"key" => legacy_key, "request_id" => "req-legacy-1"})

    legacy_conv = %{
      "metadata" => %{
        "mail_interactions" => %{
          legacy_key => %{
            "owner_id" => @owner,
            "account_id" => "internal",
            "thread_id" => "legacy-1",
            "state" => "active",
            "generation" => 1,
            "changed_at" => now,
            "request_id" => "req-legacy-1",
            "last_command" => legacy_cmd
          }
        }
      }
    }

    assert {:ok, :unchanged} = MailInteraction.plan(legacy_conv, @owner, legacy_cmd, now + 1)

    assert {:error, :mail_request_conflict} =
             MailInteraction.plan(
               legacy_conv,
               @owner,
               Map.put(legacy_cmd, "text", "different"),
               now + 1
             )
  end

  test "at byte capacity, legacy finalized last_command payloads compact in place without evicting entries" do
    now = 1_000_000_000
    bloated_text = String.duplicate("x", 4_500)

    legacy_entries =
      for i <- 1..55, into: %{} do
        key = MailInteraction.key("internal", "leg-#{i}")

        {key,
         %{
           "owner_id" => @owner,
           "account_id" => "internal",
           "thread_id" => "leg-#{i}",
           "state" => "active",
           "generation" => 1,
           "changed_at" => now + i,
           "request_id" => "req-leg-#{i}",
           "last_command" => %{
             "action" => "present",
             "key" => key,
             "request_id" => "req-leg-#{i}",
             "text" => bloated_text
           }
         }}
      end

    assert byte_size(Jason.encode!(legacy_entries)) > 250_000

    updated =
      run(
        %{"metadata" => %{"mail_interactions" => legacy_entries}},
        now + 100,
        %{
          "action" => "present",
          "automatic" => false,
          "key" => MailInteraction.key("internal", "fresh-new"),
          "request_id" => "req-fresh-new",
          "account_id" => "internal",
          "thread_id" => "fresh-new",
          "message_id" => "m-fresh",
          "text" => String.duplicate("y", 4_000)
        }
      )

    entries = MailInteraction.entries(updated)
    assert map_size(entries) == 56
    assert Map.has_key?(entries, MailInteraction.key("internal", "fresh-new"))
    assert byte_size(Jason.encode!(entries)) < 40_000

    # Compacted legacy entry still supports exact replay and conflict checks.
    leg1_key = MailInteraction.key("internal", "leg-1")
    refute Map.has_key?(entries[leg1_key]["last_command"], "text")

    assert {:ok, :unchanged} =
             MailInteraction.plan(
               updated,
               @owner,
               %{
                 "action" => "present",
                 "key" => leg1_key,
                 "request_id" => "req-leg-1",
                 "text" => bloated_text
               },
               now + 101
             )
  end

  test "at 128 capacity, stale >=14d active and settled task matters evict after Tier-1, while recent active, scheduled, pending, and active task matters never evict" do
    day = 24 * 60 * @minute
    now = 30 * day

    make_entry = fn account, thread, state, changed_at, extra ->
      Map.merge(
        %{
          "owner_id" => @owner,
          "account_id" => account,
          "thread_id" => thread,
          "state" => state,
          "generation" => 1,
          "changed_at" => changed_at
        },
        extra
      )
    end

    # 124 recent active (<14d) + 1 Tier-1 settled unlinked (1d) + 1 stale active (20d)
    # + 1 stale handled with task_id (18d) + 1 stale closed `left:` task matter (16d).
    base =
      for i <- 1..124, into: %{} do
        {MailInteraction.key("internal", "recent-#{i}"),
         make_entry.("internal", "recent-#{i}", "active", now - 2 * day + i, %{})}
      end
      |> Map.put(
        MailInteraction.key("internal", "tier1-settled"),
        make_entry.("internal", "tier1-settled", "handled", now - day, %{})
      )
      |> Map.put(
        MailInteraction.key("internal", "stale-active"),
        make_entry.("internal", "stale-active", "active", now - 20 * day, %{})
      )
      |> Map.put(
        MailInteraction.key("internal", "stale-handled-task"),
        make_entry.("internal", "stale-handled-task", "handled", now - 18 * day, %{
          "task_id" => "tsk_old"
        })
      )
      |> Map.put(
        MailInteraction.key("task", "tsk_left"),
        make_entry.("task", "tsk_left", "handled", now - 16 * day, %{
          "task_id" => "tsk_left",
          "message_id" => "left:4"
        })
      )

    # First new matter evicts Tier-1 settled unlinked matter before any Tier-2 stale matter.
    conv1 = present(%{"metadata" => %{"mail_interactions" => base}}, "new-1", "high", now)
    entries1 = MailInteraction.entries(conv1)
    assert map_size(entries1) == 128
    refute Map.has_key?(entries1, MailInteraction.key("internal", "tier1-settled"))
    assert Map.has_key?(entries1, MailInteraction.key("internal", "stale-active"))

    # Second new matter has no Tier-1 left -> evicts oldest Tier-2 (stale-active at 20d).
    conv2 = present(conv1, "new-2", "high", now + 2 * @minute)
    entries2 = MailInteraction.entries(conv2)
    assert map_size(entries2) == 128
    refute Map.has_key?(entries2, MailInteraction.key("internal", "stale-active"))
    assert Map.has_key?(entries2, MailInteraction.key("internal", "stale-handled-task"))

    # Third new matter evicts stale-handled-task at 18d.
    conv3 = present(conv2, "new-3", "high", now + 4 * @minute)
    entries3 = MailInteraction.entries(conv3)
    assert map_size(entries3) == 128
    refute Map.has_key?(entries3, MailInteraction.key("internal", "stale-handled-task"))
    assert Map.has_key?(entries3, MailInteraction.key("task", "tsk_left"))

    # Fourth new matter evicts stale closed `left:` task matter at 16d.
    conv4 = present(conv3, "new-4", "high", now + 6 * @minute)
    entries4 = MailInteraction.entries(conv4)
    assert map_size(entries4) == 128
    refute Map.has_key?(entries4, MailInteraction.key("task", "tsk_left"))

    # Fifth new matter fails: only recent (<14d) active matters remain.
    assert {:error, :mail_tracking_capacity} = present(conv4, "new-5", "high", now + 8 * @minute)

    # Protected old (>=14d) matters must NEVER evict: scheduled, pending, active
    # task-linked, handled `task` awaiting `left:` leave, recent closed `left:` task (<14d),
    # and active watched matters (via protected_keys or loop_requests fail-closed).
    watched_key = MailInteraction.key("internal", "old-watched")

    protected =
      for i <- 1..122, into: %{} do
        {MailInteraction.key("internal", "r-#{i}"),
         make_entry.("internal", "r-#{i}", "active", now - day + i, %{})}
      end
      |> Map.put(
        MailInteraction.key("internal", "old-scheduled"),
        make_entry.("internal", "old-scheduled", "active", now - 30 * day, %{
          "schedule_id" => "sch_1"
        })
      )
      |> Map.put(
        MailInteraction.key("internal", "old-pending"),
        make_entry.("internal", "old-pending", "active", now - 30 * day, %{
          "pending" => %{"command" => %{"action" => "present"}}
        })
      )
      |> Map.put(
        MailInteraction.key("internal", "old-active-task"),
        make_entry.("internal", "old-active-task", "active", now - 30 * day, %{
          "task_id" => "tsk_live"
        })
      )
      |> Map.put(
        MailInteraction.key("task", "tsk_escalated_waiting_leave"),
        make_entry.("task", "tsk_escalated_waiting_leave", "handled", now - 30 * day, %{
          "task_id" => "tsk_escalated_waiting_leave",
          "message_id" => "escalated:7"
        })
      )
      |> Map.put(
        MailInteraction.key("task", "tsk_left_recent"),
        make_entry.("task", "tsk_left_recent", "handled", now - 2 * day, %{
          "task_id" => "tsk_left_recent",
          "message_id" => "left:2"
        })
      )
      |> Map.put(
        watched_key,
        make_entry.("internal", "old-watched", "active", now - 30 * day, %{
          "loop_requests" => ["loop:abc123"]
        })
      )

    # Without explicit protected_keys, loop_requests fails closed and protects the watched matter.
    assert {:error, :mail_tracking_capacity} =
             present(%{"metadata" => %{"mail_interactions" => protected}}, "new-6", "high", now)

    # With explicit protected_keys containing the watch key, it is still protected.
    cmd = %{
      "action" => "present",
      "automatic" => false,
      "key" => MailInteraction.key("internal", "new-7"),
      "request_id" => "req-new-7",
      "account_id" => "internal",
      "thread_id" => "new-7",
      "message_id" => "m1",
      "text" => "New matter"
    }

    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => protected}},
               @owner,
               cmd,
               now,
               "t1",
               protected_keys: MapSet.new([watched_key])
             )

    # Once the watch is no longer active (not in protected_keys), the 30d untouched matter can evict.
    assert %{} =
             evicted_retired_watch =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => protected}},
               @owner,
               cmd,
               now,
               "t1",
               protected_keys: MapSet.new()
             )

    refute Map.has_key?(MailInteraction.entries(evicted_retired_watch), watched_key)
    assert Map.has_key?(MailInteraction.entries(evicted_retired_watch), cmd["key"])
  end

  test "active watches are protected from Tier-1 eviction and watch lookup failure fails closed in both Tier-1 and Tier-2" do
    day = 24 * 60 * @minute
    now = 30 * day

    make_entry = fn thread, state, changed_at, extra ->
      Map.merge(
        %{
          "owner_id" => @owner,
          "account_id" => "internal",
          "thread_id" => thread,
          "state" => state,
          "generation" => 1,
          "changed_at" => changed_at
        },
        extra
      )
    end

    watched_quiet_key = MailInteraction.key("internal", "watched-quiet")
    fresh_watch_active_key = MailInteraction.key("internal", "fresh-watch-no-wakes")
    plain_handled_key = MailInteraction.key("internal", "plain-handled")

    entries =
      for i <- 1..125, into: %{} do
        {MailInteraction.key("internal", "recent-#{i}"),
         make_entry.("recent-#{i}", "active", now - day + i, %{})}
      end
      |> Map.put(
        watched_quiet_key,
        make_entry.("watched-quiet", "quiet", now - 25 * day, %{"loop_requests" => ["loop:w1"]})
      )
      |> Map.put(
        fresh_watch_active_key,
        make_entry.("fresh-watch-no-wakes", "active", now - 20 * day, %{})
      )
      |> Map.put(
        plain_handled_key,
        make_entry.("plain-handled", "handled", now - 2 * day, %{})
      )

    cmd = %{
      "action" => "present",
      "automatic" => false,
      "key" => MailInteraction.key("internal", "incoming"),
      "request_id" => "req-incoming",
      "account_id" => "internal",
      "thread_id" => "incoming",
      "message_id" => "m1",
      "text" => "Incoming"
    }

    # With active watches resolved: Tier-1 skips the older watched quiet entry and evicts plain-handled instead.
    protected = MapSet.new([watched_quiet_key, fresh_watch_active_key])

    assert %{} =
             reserved =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => entries}},
               @owner,
               cmd,
               now,
               "t1",
               protected_keys: protected
             )

    result_entries = MailInteraction.entries(reserved)
    assert Map.has_key?(result_entries, watched_quiet_key)
    assert Map.has_key?(result_entries, fresh_watch_active_key)
    refute Map.has_key?(result_entries, plain_handled_key)

    # With watch lookup `:unavailable`: fails closed in BOTH Tier-1 (plain-handled) and
    # Tier-2 (brand-new 20d active watch with empty loop_requests) — nothing is dropped.
    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => entries}},
               @owner,
               cmd,
               now,
               "t1",
               protected_keys: :unavailable
             )

    tier2_only =
      entries
      |> Map.delete(plain_handled_key)
      |> Map.put(
        MailInteraction.key("internal", "recent-126"),
        make_entry.("recent-126", "active", now - day + 126, %{})
      )

    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => tier2_only}},
               @owner,
               cmd,
               now,
               "t1",
               protected_keys: :unavailable
             )
  end

  test "at 256 KB byte capacity with <128 entries, Tier-2 stale active matters evict after compaction" do
    day = 24 * 60 * @minute
    now = 30 * day
    big_subject = String.duplicate("s", 5_500)

    entries =
      for i <- 1..42, into: %{} do
        {MailInteraction.key("internal", "rec-#{i}"),
         %{
           "owner_id" => @owner,
           "account_id" => "internal",
           "thread_id" => "rec-#{i}",
           "state" => "active",
           "generation" => 1,
           "changed_at" => now - day + i,
           "subject" => big_subject
         }}
      end
      |> Map.put(
        MailInteraction.key("internal", "stale-byte"),
        %{
          "owner_id" => @owner,
          "account_id" => "internal",
          "thread_id" => "stale-byte",
          "state" => "active",
          "generation" => 1,
          "changed_at" => now - 20 * day,
          "subject" => String.duplicate("z", 14_000)
        }
      )

    updated =
      run(%{"metadata" => %{"mail_interactions" => entries}}, now, %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("internal", "fresh-byte"),
        "request_id" => "req-fresh-byte",
        "account_id" => "internal",
        "thread_id" => "fresh-byte",
        "message_id" => "m1",
        "subject" => big_subject,
        "text" => "Needs space"
      })

    result_entries = MailInteraction.entries(updated)
    assert Map.has_key?(result_entries, MailInteraction.key("internal", "fresh-byte"))
    refute Map.has_key?(result_entries, MailInteraction.key("internal", "stale-byte"))
  end

  test "public projection drops legacy display_names and internal presented_seq, and present clears stale presented_seq" do
    now = 1_000_000_000
    key = MailInteraction.key("slack-1", "t1")

    conversation =
      %{
        "metadata" => %{
          "mail_interactions" => %{
            key => %{
              "owner_id" => "user-1",
              "account_id" => "slack-1",
              "thread_id" => "t1",
              "message_id" => "m0",
              "generation" => 1,
              "state" => "active",
              "presented_seq" => 42,
              "display_names" => %{"channels" => %{"C01" => "general"}}
            }
          }
        }
      }

    public_before = MailInteraction.public(MailInteraction.entries(conversation)[key])
    refute Map.has_key?(public_before, "display_names")
    refute Map.has_key?(public_before, "presented_seq")

    updated =
      run(conversation, now, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "key" => key,
        "generation" => 1,
        "request_id" => "req-clear-seq",
        "account_id" => "slack-1",
        "thread_id" => "t1",
        "message_id" => "m1",
        "source_url" => "https://acme.slack.com/archives/C01/p1",
        "channel" => "#general",
        "text" => "Ping"
      })

    entry = MailInteraction.entries(updated)[key]
    refute Map.has_key?(entry, "presented_seq")
    refute Map.has_key?(MailInteraction.public(entry), "display_names")
  end

  test "Tier-3 evicts oldest unlinked automatic active reminders (>=3d) once Tier-1 and Tier-2 are exhausted, while preserving recent, manual, linked, and watched matters" do
    day = 24 * 60 * @minute
    now = 20 * day

    make_entry = fn thread, changed_at, extra ->
      Map.merge(
        %{
          "owner_id" => @owner,
          "account_id" => "ext-slack",
          "thread_id" => thread,
          "state" => "active",
          "automatic" => true,
          "generation" => 1,
          "changed_at" => changed_at,
          "decision" => %{"decision" => "notify", "decided_at" => changed_at}
        },
        extra
      )
    end

    oldest_auto_key = MailInteraction.key("ext-slack", "auto-5d")
    newer_auto_key = MailInteraction.key("ext-slack", "auto-4d")
    manual_6d_key = MailInteraction.key("ext-slack", "manual-6d")
    linked_auto_key = MailInteraction.key("ext-slack", "auto-task-8d")
    watched_auto_key = MailInteraction.key("ext-slack", "auto-watched-9d")

    entries =
      for i <- 1..123, into: %{} do
        {MailInteraction.key("ext-slack", "recent-auto-#{i}"),
         make_entry.("recent-auto-#{i}", now - 2 * day + i, %{})}
      end
      |> Map.put(oldest_auto_key, make_entry.("auto-5d", now - 5 * day, %{}))
      |> Map.put(newer_auto_key, make_entry.("auto-4d", now - 4 * day, %{}))
      |> Map.put(manual_6d_key, make_entry.("manual-6d", now - 6 * day, %{"automatic" => false}))
      |> Map.put(
        linked_auto_key,
        make_entry.("auto-task-8d", now - 8 * day, %{"task_id" => "tsk_live"})
      )
      |> Map.put(watched_auto_key, make_entry.("auto-watched-9d", now - 9 * day, %{}))

    cmd = fn id ->
      %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("ext-slack", id),
        "request_id" => "req-#{id}",
        "account_id" => "ext-slack",
        "thread_id" => id,
        "message_id" => "m1",
        "text" => "New matter #{id}"
      }
    end

    protected = MapSet.new([watched_auto_key])

    # Watch lookup failure fails closed for Tier-3 as well.
    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => entries}},
               @owner,
               cmd.("blocked"),
               now,
               "t0",
               protected_keys: :unavailable
             )

    # First insert evicts the oldest unlinked >=3d automatic active entry (`auto-5d`),
    # skipping manual-6d, auto-task-8d, and watched auto-watched-9d.
    assert %{} =
             conv1 =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => entries}},
               @owner,
               cmd.("new-1"),
               now,
               "t1",
               protected_keys: protected
             )

    e1 = MailInteraction.entries(conv1)
    assert map_size(e1) == 128
    refute Map.has_key?(e1, oldest_auto_key)
    assert Map.has_key?(e1, newer_auto_key)
    assert Map.has_key?(e1, manual_6d_key)
    assert Map.has_key?(e1, linked_auto_key)
    assert Map.has_key?(e1, watched_auto_key)

    # Second insert evicts `auto-4d`.
    assert %{} =
             conv2 =
             MailInteraction.reserve(conv1, @owner, cmd.("new-2"), now + 1, "t2",
               protected_keys: protected
             )

    e2 = MailInteraction.entries(conv2)
    refute Map.has_key?(e2, newer_auto_key)

    # Third insert fails: only <3d automatic, <14d manual, task-linked, and watched remain.
    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(conv2, @owner, cmd.("new-3"), now + 2, "t3",
               protected_keys: protected
             )
  end

  test "budget reopen timestamp always opens the exact pool even when stored spend history exceeds the current cap" do
    day = 24 * 60 * @minute
    now = 10 * day

    cases = [
      {"sent_at", 16, fn conv, t -> MailInteraction.automatic_budget(conv, @owner, t, false) end},
      {"notified_at", 8,
       fn conv, t -> MailInteraction.notification_budget(conv, @owner, t, false) end},
      {"reserve_sent_at", 6,
       fn conv, t -> MailInteraction.reserve_budget(conv, @owner, :handoff, t) end},
      {"reserve_notified_at", 4,
       fn conv, t -> MailInteraction.reserve_budget(conv, @owner, :notification, t) end},
      {"code_sent_at", 6,
       fn conv, t -> MailInteraction.code_budget(conv, @owner, :handoff, t) end},
      {"code_notified_at", 6,
       fn conv, t -> MailInteraction.code_budget(conv, @owner, :notification, t) end},
      {"prep_sent_at", 12,
       fn conv, t -> MailInteraction.prep_budget(conv, @owner, :handoff, t) end},
      {"prep_notified_at", 8,
       fn conv, t -> MailInteraction.prep_budget(conv, @owner, :notification, t) end},
      {"signal_sent_at", 4,
       fn conv, t -> MailInteraction.signal_budget(conv, @owner, :handoff, t) end},
      {"signal_notified_at", 2,
       fn conv, t -> MailInteraction.signal_budget(conv, @owner, :notification, t) end}
    ]

    for {field, limit, check} <- cases, extra <- [0, 1, 3, 5] do
      count = limit + extra
      # Spread timestamps across the last 23 hours; oldest is earliest, newest is 5m ago.
      spends =
        for i <- 0..(count - 1) do
          now - 5 * @minute - i * 40 * @minute
        end

      conv = %{"metadata" => %{"proactive" => %{@owner => %{field => spends}}}}

      assert {:closed, reopen_at} = check.(conv, now)
      assert reopen_at > now
      assert {:open, remaining} = check.(conv, reopen_at)
      assert remaining >= 1
    end
  end

  test "plan reports stale generation and handled state before automatic budget exhaustion" do
    now = 1_000_000_000
    conversation = present(%{"metadata" => %{}}, "t1", "high", now)
    key = MailInteraction.key("internal", "t1")

    # Exhaust both ordinary handoff (16/day) and notification (8/day) pools.
    exhausted =
      put_in(conversation, ["metadata", "proactive", @owner], %{
        "sent_at" => List.duplicate(now - @minute, 16),
        "notified_at" => List.duplicate(now - @minute, 8)
      })

    # Stale generation on automatic present/notify reports :mail_source_changed, not budget exhausted.
    assert {:error, :mail_source_changed} =
             MailInteraction.plan(
               exhausted,
               @owner,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "key" => key,
                 "generation" => 999,
                 "request_id" => "stale-present",
                 "message_id" => "m2",
                 "text" => "Stale"
               },
               now
             )

    assert {:error, :mail_source_changed} =
             MailInteraction.plan(
               exhausted,
               @owner,
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => 999,
                 "request_id" => "stale-notify"
               },
               now
             )

    # Mark t1 handled, then re-present the same message_id under an exhausted budget -> :mail_source_handled.
    handled = decide(exhausted, "t1", "handled", "h-1", now)
    handled_gen = MailInteraction.entries(handled)[key]["generation"]

    assert {:error, :mail_source_handled} =
             MailInteraction.plan(
               handled,
               @owner,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "key" => key,
                 "generation" => handled_gen,
                 "request_id" => "dup-present",
                 "message_id" => "m1",
                 "text" => "Duplicate"
               },
               now
             )
  end

  test "eager compaction shrinks legacy finalized entries well below 256 KB while preserving active and reader contracts" do
    day = 24 * 60 * @minute
    now = 30 * day
    long_prose = String.duplicate("Detailed explanation sentence. ", 20)

    legacy_quiet_cmd = %{
      "action" => "quiet",
      "key" => MailInteraction.key("ca_gmail", "quiet-old"),
      "generation" => 1,
      "request_id" => "req-quiet-old",
      "reason" => long_prose
    }

    legacy_entries =
      for i <- 1..60, into: %{} do
        k = MailInteraction.key("ca_gmail", "old-quiet-#{i}")

        {k,
         %{
           "owner_id" => @owner,
           "account_id" => "ca_gmail",
           "thread_id" => "old-quiet-#{i}",
           "message_id" => "m-#{i}",
           "subject" => "Newsletter #{i}",
           "source_url" => "https://mail.google.com/mail/u/0/#inbox/t#{i}",
           "state" => "quiet",
           "automatic" => true,
           "generation" => 1,
           "changed_at" => now - 10 * day,
           "request_id" => "req-old-#{i}",
           "last_command" => %{
             "action" => "quiet",
             "key" => k,
             "generation" => 1,
             "request_id" => "req-old-#{i}",
             "reason" => long_prose
           },
           "decision" => %{
             "decision" => "quiet",
             "reason" => long_prose,
             "decided_at" => now - 10 * day
           },
           "assessment" => %{
             "role" => "reference",
             "cost" => long_prose,
             "due" => nil,
             "reversible" => true,
             "code" => rem(i, 10) == 0
           },
           "continues" => %{
             "key" => "prev-#{i}",
             "subject" => "Earlier launch thread #{i}",
             "reason" => long_prose,
             "decision" => "quiet",
             "urgency" => "normal"
           },
           "followup_reason" => long_prose,
           "read" => %{
             "tool" => "composio.execute",
             "arguments" => %{
               "tool_slug" => "GMAIL_FETCH_MESSAGE_BY_THREAD_ID",
               "connected_account_id" => "ca_gmail",
               "arguments" => %{"thread_id" => "old-quiet-#{i}", "user_id" => "me"}
             }
           },
           "error" => nil,
           "run_at" => nil,
           "schedule_id" => nil,
           "task_id" => nil,
           "loop_requests" => [],
           "display_names" => %{"channels" => %{"C1" => "general"}}
         }}
      end
      |> Map.put(
        legacy_quiet_cmd["key"],
        %{
          "owner_id" => @owner,
          "account_id" => "ca_gmail",
          "thread_id" => "quiet-old",
          "state" => "quiet",
          "automatic" => true,
          "generation" => 1,
          "changed_at" => now - 10 * day,
          "request_id" => legacy_quiet_cmd["request_id"],
          "last_command" => legacy_quiet_cmd,
          "decision" => %{
            "decision" => "quiet",
            "reason" => long_prose,
            "decided_at" => now - 10 * day
          }
        }
      )
      |> Map.put(
        MailInteraction.key("ca_gmail", "recent-active"),
        %{
          "owner_id" => @owner,
          "account_id" => "ca_gmail",
          "thread_id" => "recent-active",
          "state" => "active",
          "automatic" => true,
          "pool" => "reserve",
          "generation" => 1,
          "changed_at" => now - day,
          "assessment" => due_in(now, 2 * 60 * @minute),
          "decision" => %{
            "decision" => "notify",
            "reason" => long_prose,
            "decided_at" => now - day
          },
          "read" => %{
            "tool" => "composio.execute",
            "arguments" => %{
              "tool_slug" => "GMAIL_FETCH_MESSAGE_BY_THREAD_ID",
              "connected_account_id" => "ca_gmail",
              "arguments" => %{"thread_id" => "recent-active"}
            }
          }
        }
      )
      |> Map.put(
        MailInteraction.key("ca_gmail", "recent-handled"),
        %{
          "owner_id" => @owner,
          "account_id" => "ca_gmail",
          "thread_id" => "recent-handled",
          "state" => "handled",
          "automatic" => true,
          "generation" => 2,
          "changed_at" => now - day,
          "assessment" => due_in(now, 2 * 60 * @minute),
          "decision" => %{
            "decision" => "notify",
            "reason" => long_prose,
            "decided_at" => now - day
          }
        }
      )
      |> Map.put(
        MailInteraction.key("ca_gmail", "recent-snoozed"),
        %{
          "owner_id" => @owner,
          "account_id" => "ca_gmail",
          "thread_id" => "recent-snoozed",
          "state" => "snoozed",
          "automatic" => false,
          "generation" => 1,
          "changed_at" => now - day,
          "schedule_id" => "sched-1",
          "run_at" => now + day,
          "followup_reason" => "Remind before Friday launch"
        }
      )

    before_bytes = byte_size(Jason.encode!(legacy_entries))
    assert before_bytes > 200_000 and before_bytes < 256_000

    # A single normal write below 256 KB eagerly compacts all legacy entries without evicting any.
    updated =
      run(%{"metadata" => %{"mail_interactions" => legacy_entries}}, now, %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("ca_gmail", "fresh-trigger"),
        "request_id" => "req-fresh-trigger",
        "account_id" => "ca_gmail",
        "thread_id" => "fresh-trigger",
        "message_id" => "m-fresh",
        "subject" => "Fresh matter",
        "text" => "Please review"
      })

    entries = MailInteraction.entries(updated)
    after_bytes = byte_size(Jason.encode!(entries))

    assert map_size(entries) == map_size(legacy_entries) + 1
    assert after_bytes < 100_000

    # Old quiet entries drop verbose prose, nil keys, display_names, and full read args
    # while retaining continues.subject, provider skeleton, and code flag for MemberPortrait.
    q10 = entries[MailInteraction.key("ca_gmail", "old-quiet-10")]
    assert q10["continues"] == %{"subject" => "Earlier launch thread 10"}
    assert q10["assessment"] == %{"code" => true}
    assert q10["decision"] == %{"decision" => "quiet", "decided_at" => now - 10 * day}

    assert q10["read"] == %{
             "tool" => "composio.execute",
             "arguments" => %{"tool_slug" => "GMAIL_FETCH_MESSAGE_BY_THREAD_ID"}
           }

    refute Map.has_key?(q10, "followup_reason")
    refute Map.has_key?(q10, "display_names")
    refute Map.has_key?(q10, "task_id")

    q1 = entries[MailInteraction.key("ca_gmail", "old-quiet-1")]
    refute Map.has_key?(q1, "assessment")

    # Compacted legacy last_command still supports exact replay and conflict detection.
    assert {:ok, :unchanged} = MailInteraction.plan(updated, @owner, legacy_quiet_cmd, now + 1)

    assert {:error, :mail_request_conflict} =
             MailInteraction.plan(
               updated,
               @owner,
               Map.put(legacy_quiet_cmd, "reason", "different"),
               now + 1
             )

    # Recent active entry preserves full reserve-eligible assessment and full read recipe,
    # with decision reason bounded to 200 chars.
    active = entries[MailInteraction.key("ca_gmail", "recent-active")]
    assert MailInteraction.reserve_eligible?(active["assessment"], now)
    assert get_in(active, ["read", "arguments", "arguments", "thread_id"]) == "recent-active"
    assert String.length(active["decision"]["reason"]) <= 200

    # Recent handled entry strips verbose cost prose while retaining `due` for
    # ProactiveCheck's 7-day duplicate/escalation checks.
    recent_handled = entries[MailInteraction.key("ca_gmail", "recent-handled")]
    assert is_binary(get_in(recent_handled, ["assessment", "due"]))
    refute Map.has_key?(recent_handled["assessment"], "cost")

    # Snoozed entry keeps its followup_reason and schedule_id.
    snoozed = entries[MailInteraction.key("ca_gmail", "recent-snoozed")]
    assert snoozed["followup_reason"] == "Remind before Friday launch"
    assert snoozed["schedule_id"] == "sched-1"
  end

  test "close_advice transitions a notified active automatic entry to handled once, spends zero quota, and rejects ineligible entries" do
    now = 1_796_640_000_000
    key = MailInteraction.key("ca_outlook", "testflight-105")

    # Exhaust both ordinary handoff/notification and signal notification pools first.
    conv = %{"metadata" => %{}}

    conv =
      Enum.reduce(1..8, conv, fn idx, acc ->
        k = MailInteraction.key("ca_outlook", "other-#{idx}")
        t = now - (9 - idx) * 20 * @minute

        acc
        |> run(t, %{
          "action" => "present",
          "automatic" => true,
          "key" => k,
          "request_id" => "present-other-#{idx}",
          "account_id" => "ca_outlook",
          "thread_id" => "other-#{idx}",
          "message_id" => "m-other-#{idx}",
          "subject" => "Other #{idx}",
          "text" => "Other #{idx}"
        })
        |> run(t + 1_000, %{
          "action" => "notify",
          "key" => k,
          "generation" => 1,
          "request_id" => "notify-other-#{idx}",
          "reason" => "Notified #{idx}"
        })
      end)

    # Create a notified signal matter (using signal pool so we can present & notify cleanly).
    conv =
      conv
      |> run(now - 20 * @minute, %{
        "action" => "present",
        "automatic" => true,
        "pool" => "signal",
        "assessment" => %{"role" => "act", "signal" => true, "code" => false},
        "key" => key,
        "request_id" => "present-tf-105",
        "account_id" => "ca_outlook",
        "thread_id" => "testflight-105",
        "message_id" => "msg-105",
        "subject" => "App Store Connect: Comma 1.0.5 (27) rejected",
        "text" => "Do not click Re-run; dispatch version_bump=patch."
      })

    # Before notify (pre-delivery race: decision is nil), close_advice is rejected.
    assert {:error, :mail_close_advice_not_eligible} =
             MailInteraction.plan(
               conv,
               @owner,
               %{
                 "action" => "close_advice",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "close-early",
                 "text" => "Superseded by 1.0.6 (27)"
               },
               now
             )

    # Notify the owner on the signal pool, then exhaust the remaining signal notification slot too.
    conv =
      conv
      |> run(now - 19 * @minute, %{
        "action" => "notify",
        "key" => key,
        "generation" => 1,
        "request_id" => "notify-tf-105",
        "reason" => "Delivered release blocker fix"
      })

    assert {:closed, _} = MailInteraction.notification_budget(conv, @owner, now)
    assert {:closed, _} = MailInteraction.signal_budget(conv, @owner, :notification, now)

    close_cmd = %{
      "action" => "close_advice",
      "key" => key,
      "generation" => 1,
      "request_id" => "close-tf-105",
      "text" => "Comma 1.0.6 (27) finished TestFlight processing.",
      "resolution" => %{
        "kind" => "resolved",
        "title" => "Comma 1.0.6 (27) is ready to test",
        "summary" => "Comma 1.0.6 (27) completed TestFlight processing.",
        "target" => %{
          "version" => [1, 0, 6],
          "build" => 27,
          "tokens" => ["comma", "testflight"],
          "label" => "1.0.6 (27)"
        }
      }
    }

    # Succeeds even when both ordinary and signal notification pools are closed.
    closed = run(conv, now, close_cmd)
    entry = MailInteraction.entries(closed)[key]
    assert entry["state"] == "handled"
    assert entry["generation"] == 2
    assert entry["resolution"]["advice_closed"] == true
    assert entry["resolution"]["target"]["version"] == [1, 0, 6]
    assert entry["resolution"]["target"]["build"] == 27

    # Zero budget spent: ordinary handoff count unchanged.
    assert MailInteraction.automatic_budget(closed, @owner, now) ==
             MailInteraction.automatic_budget(conv, @owner, now)

    # Same request_id replays idempotently as unchanged.
    assert {:ok, :unchanged} = MailInteraction.plan(closed, @owner, close_cmd, now + 1_000)

    # Stale generation is rejected, and new generation is already handled so cannot close again.
    assert {:error, :mail_source_changed} =
             MailInteraction.plan(
               closed,
               @owner,
               Map.put(close_cmd, "request_id", "close-tf-105-dup-1"),
               now + 1_000
             )

    assert {:error, :mail_close_advice_not_eligible} =
             MailInteraction.plan(
               closed,
               @owner,
               Map.merge(close_cmd, %{"generation" => 2, "request_id" => "close-tf-105-dup-2"}),
               now + 1_000
             )

    # Quiet entry cannot trigger close_advice.
    quiet_key = MailInteraction.key("ca_outlook", "quiet-one")

    quiet_conv =
      %{"metadata" => %{}}
      |> run(now - 5 * @minute, %{
        "action" => "present",
        "automatic" => true,
        "key" => quiet_key,
        "request_id" => "present-quiet-one",
        "account_id" => "ca_outlook",
        "thread_id" => "quiet-one",
        "message_id" => "m-quiet",
        "subject" => "Quiet item",
        "text" => "Quiet"
      })
      |> run(now - 4 * @minute, %{
        "action" => "quiet",
        "key" => quiet_key,
        "generation" => 1,
        "request_id" => "quiet-one",
        "reason" => "Already fixed"
      })

    assert {:error, :mail_close_advice_not_eligible} =
             MailInteraction.plan(
               quiet_conv,
               @owner,
               %{
                 "action" => "close_advice",
                 "key" => quiet_key,
                 "generation" => 2,
                 "request_id" => "close-quiet-one",
                 "text" => "Resolved"
               },
               now
             )
  end

  test "a new present generation clears any previous direct_home home_message_id" do
    now = 1_760_000_000_000
    key = MailInteraction.key("ca_mail", "mixed-gen-1")

    conv1 =
      run(%{"metadata" => %{}}, now, %{
        "action" => "present",
        "automatic" => true,
        "pool" => "ordinary",
        "assessment" => %{"role" => "act", "reversible" => true},
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "Gen 1 direct"}],
          "reason" => "direct_gen_1"
        },
        "key" => key,
        "request_id" => "present-gen-1",
        "account_id" => "ca_mail",
        "thread_id" => "mixed-gen-1",
        "message_id" => "m1",
        "text" => "Gen 1 direct"
      })

    entry1 =
      conv1
      |> MailInteraction.raw_entry(key)
      |> Map.put("home_message_id", "msg_direct_gen_1")

    conv1_committed = MailInteraction.commit(conv1, key, entry1, "t1", now)
    assert MailInteraction.entries(conv1_committed)[key]["home_message_id"] == "msg_direct_gen_1"

    conv2 =
      run(conv1_committed, now + 60 * @minute, %{
        "action" => "present",
        "automatic" => true,
        "pool" => "ordinary",
        "assessment" => %{"role" => "act", "reversible" => true},
        "key" => key,
        "generation" => 1,
        "request_id" => "present-gen-2",
        "account_id" => "ca_mail",
        "thread_id" => "mixed-gen-1",
        "message_id" => "m2",
        "text" => "Gen 2 router handoff"
      })

    entry2 = MailInteraction.entries(conv2)[key]
    assert entry2["generation"] == 2
    assert is_nil(entry2["home_message_id"])
    assert is_nil(entry2["decision"])
  end

  test "track clears previous direct_home home_message_id and presented_seq so next generation notify is not folded" do
    now = 1_760_000_000_000
    key = MailInteraction.key("ca_mail", "direct-track-notify-1")

    conv1 =
      run(%{"metadata" => %{}}, now, %{
        "action" => "present",
        "automatic" => true,
        "pool" => "ordinary",
        "assessment" => %{"role" => "act", "reversible" => true},
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "Gen 1 direct"}],
          "reason" => "direct_gen_1"
        },
        "key" => key,
        "request_id" => "present-direct-track-1",
        "account_id" => "ca_mail",
        "thread_id" => "direct-track-notify-1",
        "message_id" => "m1",
        "text" => "Gen 1 direct"
      })

    entry1 =
      conv1
      |> MailInteraction.raw_entry(key)
      |> Map.put("home_message_id", "msg_direct_track_1")
      |> Map.put("presented_seq", 42)

    conv1_committed = MailInteraction.commit(conv1, key, entry1, "t1", now)

    conv2 =
      run(conv1_committed, now + 45 * @minute, %{
        "action" => "track",
        "key" => key,
        "generation" => 1,
        "request_id" => "track-direct-gen-2",
        "account_id" => "ca_mail",
        "thread_id" => "direct-track-notify-1",
        "message_id" => "m2",
        "subject" => "Follow-up tracked observation"
      })

    raw2 = MailInteraction.raw_entry(conv2, key)
    assert raw2["generation"] == 2
    assert is_nil(raw2["home_message_id"])
    assert is_nil(raw2["presented_seq"])

    assert {:ok,
            %{"decision" => %{"decision" => "notify", "reason" => "Gen 2 explicit notification"}}} =
             MailInteraction.plan(
               conv2,
               @owner,
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => 2,
                 "request_id" => "notify-after-track-2",
                 "reason" => "Gen 2 explicit notification"
               },
               now + 46 * @minute
             )
  end

  test "snooze preserves home_message_id for station_task cards so late still.fail answers can fold them" do
    now = 1_760_000_000_000
    key = MailInteraction.key("station_task", "station:dev_1:CHAT/10")

    conv1 =
      run(%{"metadata" => %{}}, now, %{
        "action" => "present",
        "automatic" => true,
        "pool" => "ordinary",
        "assessment" => %{"role" => "act", "reversible" => true},
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "Station task options card"}],
          "reason" => "direct_station_task"
        },
        "key" => key,
        "request_id" => "present-station-snooze-1",
        "account_id" => "station_task",
        "thread_id" => "station:dev_1:CHAT/10",
        "message_id" => "obs-1",
        "text" => "Station task options card"
      })

    entry1 =
      conv1
      |> MailInteraction.raw_entry(key)
      |> Map.put("home_message_id", "msg_station_card_1")

    conv1_committed = MailInteraction.commit(conv1, key, entry1, "t1", now)

    conv2 =
      run(conv1_committed, now + 5 * @minute, %{
        "action" => "snooze",
        "key" => key,
        "generation" => 1,
        "request_id" => "snooze-station-card-1",
        "run_at" => now + 60 * @minute,
        "reason" => "Check later"
      })

    assert MailInteraction.entries(conv2)[key]["home_message_id"] == "msg_station_card_1"
    assert MailInteraction.entries(conv2)[key]["state"] == "snoozed"
  end
end
