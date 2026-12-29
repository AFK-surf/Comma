defmodule SalixIM.MailInteractionTest do
  use SystemsClock.Case, async: true

  alias SalixIM.MailInteraction

  @owner "user-1"
  @minute 60 * 1000

  test "only verified Home answers survive settlement as bounded negative receipts" do
    now = 20 * 86_400_000
    assert MailInteraction.card_feedback(%{}, @owner, now) == []

    settle = fn conv, n, at, opts ->
      thread = "thread-#{n}"
      key = MailInteraction.key("internal", thread)
      active = present(conv, thread, "normal", at)
      entry = MailInteraction.raw_entry(active, key)

      command = %{
        "action" => "handled",
        "generation" => entry["generation"],
        "key" => key,
        "request_id" => "card-dismiss:#{n}",
        "scope" => %{"key" => "github_repo:acme/tools", "label" => "acme/tools"},
        "resolution" => %{"kind" => "card_dismissed", "dismissed" => true},
        "verified_card" => true
      }

      pending = MailInteraction.reserve(active, @owner, command, at, "t", opts)
      refute Enum.any?(MailInteraction.card_feedback(pending, @owner, at), &(&1["key"] == key))

      replay = MailInteraction.reserve(pending, @owner, command, at + 1, "t")
      final = MailInteraction.raw_entry(replay, key) |> Map.delete("pending")
      MailInteraction.commit(replay, key, final, "t", at + 1)
    end

    forged = settle.(%{}, 0, now, [])
    assert MailInteraction.card_feedback(forged, @owner, now) == []

    assert {:error, :invalid_proactive_interaction} =
             MailInteraction.record_interaction_receipt(
               forged,
               @owner,
               %{"message_id" => "q1", "key" => "k", "action" => "skipped"},
               now
             )

    full =
      Enum.reduce(34..1//-1, forged, fn n, acc ->
        settle.(acc, n, now, verified_card: true)
      end)

    rows = MailInteraction.card_feedback(full, @owner, now)
    keys = Enum.map(1..34, &MailInteraction.key("internal", "thread-#{&1}")) |> Enum.sort()
    assert Enum.map(rows, & &1["key"]) == Enum.take(keys, 32)

    assert Enum.all?(
             rows,
             &(&1["at"] == now and &1["action"] == "dismissed" and
                 &1["scope"] == "github_repo:acme/tools")
           )

    assert MailInteraction.card_feedback(full, "another-owner", now) == []
    assert MailInteraction.card_feedback(full, @owner, now + 14 * 86_400_000 + 1) == []
    assert MailInteraction.interaction_receipts(full, @owner, now) == []

    newer = settle.(full, 35, now + 2, verified_card: true)
    assert [latest | rest] = MailInteraction.card_feedback(newer, @owner, now + 2)
    assert latest["key"] == MailInteraction.key("internal", "thread-35")
    assert rest == Enum.take(rows, 31)
    expired = settle.(newer, 36, now + 15 * 86_400_000, verified_card: true)

    assert [%{"action" => "dismissed"}] =
             get_in(expired, ["metadata", "proactive", @owner, "card_feedback"])
  end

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

  test "automatic handoffs and notifications admit consecutively across all pools with no caps or spacing and record quiet decisions" do
    now = 1_000_000_000
    conversation = %{"metadata" => %{}}

    conversation = present(conversation, "a", "high", now)
    # Concurrent in-flight ordinary handoffs are not blocked by spacing or inflight caps.
    conversation = present(conversation, "b", "high", now + 1)

    conversation = decide(conversation, "a", "quiet", "d1", now + 2)

    assert %{"state" => "quiet", "decision" => %{"decision" => "quiet", "decided_at" => decided}} =
             MailInteraction.entries(conversation)[MailInteraction.key("internal", "a")]

    assert decided == now + 2

    # More than the former 16/day handoff and 8/day notification caps succeed back-to-back.
    conversation =
      Enum.reduce(1..18, conversation, fn i, acc ->
        acc
        |> present("ord-#{i}", "high", now + 10 + i, "ordinary")
        |> decide("ord-#{i}", "notify", "d-ord-#{i}", now + 10 + i)
      end)

    # More than the former 4/day reserve and 6/day code caps also succeed back-to-back.
    conversation =
      Enum.reduce(1..7, conversation, fn i, acc ->
        acc
        |> present("res-#{i}", "critical", now + 40 + i, "reserve")
        |> decide("res-#{i}", "notify", "d-res-#{i}", now + 40 + i)
        |> present("code-#{i}", "high", now + 60 + i, "code")
        |> decide("code-#{i}", "notify", "d-code-#{i}", now + 60 + i)
      end)

    owner_meta = get_in(conversation, ["metadata", "proactive", @owner]) || %{}

    for key <-
          ~w(sent_at notified_at reserve_sent_at reserve_notified_at code_sent_at code_notified_at inflight) do
      refute Map.has_key?(owner_meta, key)
    end
  end

  test "a retried notify on one observation is idempotent; a new observation may notify again" do
    now = 1_000_000_000
    key = MailInteraction.key("internal", "a")
    conversation = present(%{"metadata" => %{}}, "a", "critical", now, "reserve")
    conversation = decide(conversation, "a", "notify", "d-1", now)

    # The retry has a new request_id but the same generation and observation.
    assert decide(conversation, "a", "notify", "d-2", now + 1) == conversation
    assert get_in(MailInteraction.entries(conversation), [key, "decision", "decided_at"]) == now

    conversation = decide(conversation, "a", "track", "t-2", now + 2)
    conversation = decide(conversation, "a", "notify", "d-3", now + 3)

    assert get_in(MailInteraction.entries(conversation), [key, "decision", "decided_at"]) ==
             now + 3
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

  test "agent and agent_code pools admit station_task and task matters without caps and preserve pool metadata" do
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

    code_assessment = Map.put(due_in(now, 10 * @minute), "code", true)

    conversation =
      Enum.reduce(1..35, %{"metadata" => %{}}, fn i, acc ->
        account = if i == 1, do: "task", else: "station_task"
        thread = "ag-#{i}"

        acc
        |> present_agent.(account, thread, "agent", nil, now + i, "m-#{i}")
        |> notify_agent.(account, thread, "n-ag-#{i}", now + i)
      end)

    conversation =
      present_agent.(
        conversation,
        "station_task",
        "login-1",
        "agent_code",
        code_assessment,
        now + 100,
        "m1"
      )
      |> notify_agent.("station_task", "login-1", "n-login-1", now + 101)

    entries = MailInteraction.entries(conversation)
    assert entries[MailInteraction.key("task", "ag-1")]["pool"] == "agent"

    assert entries[MailInteraction.key("station_task", "ag-35")]["decision"]["decision"] ==
             "notify"

    assert entries[MailInteraction.key("station_task", "login-1")]["pool"] == "agent_code"
    assert MailInteraction.normalize_pool("agent_code") == :agent_code
    assert MailInteraction.normalize_pool("bogus") == :ordinary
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

  test "signal and prep never qualify for reserve, admit without caps, and direct_home records custom decision reasons" do
    now = 1_000_000_000

    # Neither signal nor prep qualifies for the emergency reserve even if given a cost/due.
    refute MailInteraction.reserve_eligible?(Map.put(due_in(now, @minute), "signal", true), now)
    refute MailInteraction.reserve_eligible?(Map.put(due_in(now, @minute), "prep", true), now)

    conv =
      Enum.reduce(1..5, %{"metadata" => %{}}, fn i, acc ->
        acc
        |> run(now + i, %{
          "action" => "present",
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "signal",
          "assessment" => %{"role" => "reference", "signal" => true},
          "key" => MailInteraction.key("internal", "sig-#{i}"),
          "request_id" => "check:sig-#{i}",
          "account_id" => "internal",
          "thread_id" => "sig-#{i}",
          "message_id" => "m1",
          "text" => "Signal #{i}"
        })
        |> decide("sig-#{i}", "notify", "d-sig-#{i}", now + i)
      end)

    conv =
      Enum.reduce(1..10, conv, fn i, acc ->
        acc
        |> run(now + 20 + i, %{
          "action" => "present",
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "prep",
          "assessment" => %{"role" => "reference", "signal" => true, "prep" => true},
          "key" => MailInteraction.key("internal", "prep-#{i}"),
          "request_id" => "check:prep-#{i}",
          "account_id" => "internal",
          "thread_id" => "prep-#{i}",
          "message_id" => "m1",
          "text" => "Meeting prep #{i}"
        })
        |> decide("prep-#{i}", "notify", "d-prep-#{i}", now + 20 + i)
      end)

    entries = MailInteraction.entries(conv)
    assert entries[MailInteraction.key("internal", "sig-5")]["decision"]["decision"] == "notify"
    assert entries[MailInteraction.key("internal", "prep-10")]["decision"]["decision"] == "notify"

    # Direct Home automatic handoffs record custom decision reasons cleanly without inflight/spend metadata.
    code_conv =
      Enum.reduce(1..8, %{"metadata" => %{}}, fn i, acc ->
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

    assert MailInteraction.entries(code_conv)[MailInteraction.key("ca-mail", "code-1")][
             "decision"
           ]["reason"] == "direct_verification_code"

    assert MailInteraction.entries(code_conv)[MailInteraction.key("ca-mail", "code-8")][
             "decision"
           ]["decision"] == "notify"

    refute get_in(code_conv, ["metadata", "proactive", @owner, "inflight"])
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
              "covered_by" => %{"generation" => 3, "message_id" => "earlier"},
              "display_names" => %{"channels" => %{"C01" => "general"}}
            }
          }
        }
      }

    public_before = MailInteraction.public(MailInteraction.entries(conversation)[key])
    refute Map.has_key?(public_before, "display_names")
    refute Map.has_key?(public_before, "presented_seq")
    refute Map.has_key?(public_before, "covered_by")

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
    refute Map.has_key?(entry, "covered_by")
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

    # Third insert has exhausted Tier-1, Tier-2, and Tier-3 (>=3d): Tier-4 overflow
    # evicts the oldest remaining unlinked automatic active reminder (`recent-auto-1`)
    # while still preserving manual, task-linked, and watched matters.
    oldest_recent_auto_key = MailInteraction.key("ext-slack", "recent-auto-1")
    second_recent_auto_key = MailInteraction.key("ext-slack", "recent-auto-2")

    assert %{} =
             conv3 =
             MailInteraction.reserve(conv2, @owner, cmd.("new-3"), now + 2, "t3",
               protected_keys: protected
             )

    e3 = MailInteraction.entries(conv3)
    assert map_size(e3) == 128
    refute Map.has_key?(e3, oldest_recent_auto_key)
    assert Map.has_key?(e3, second_recent_auto_key)
    assert Map.has_key?(e3, manual_6d_key)
    assert Map.has_key?(e3, linked_auto_key)
    assert Map.has_key?(e3, watched_auto_key)

    # Watch lookup failure still fails closed on Tier-4 overflow.
    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(conv3, @owner, cmd.("blocked-t4"), now + 3, "t4",
               protected_keys: :unavailable
             )
  end

  test "Tier-4 overflow clears <3d automatic active reminders at both 128-entry and 256 KB byte capacity without touching protected matters" do
    hour = 60 * @minute
    now = 10 * 24 * hour
    long_reason = String.duplicate("x", 180)

    make_auto = fn i, changed_at, extra ->
      Map.merge(
        %{
          "owner_id" => @owner,
          "account_id" => "ext-slack",
          "thread_id" => "routine:obs-#{i}",
          "state" => "active",
          "automatic" => true,
          "generation" => 1,
          "changed_at" => changed_at,
          "subject" => "Thread burst #{i} " <> String.duplicate("s", 120),
          "source_url" => "https://team.slack.com/archives/C1/p#{1_000_000 + i}",
          "decision" => %{
            "decision" => "notify",
            "reason" => long_reason,
            "decided_at" => changed_at
          },
          "assessment" => %{
            "role" => "owner",
            "cost" => long_reason,
            "reversible" => true
          },
          "read" => %{
            "tool" => "recommendation.read",
            "arguments" => %{
              "source_id" => "ext-slack",
              "item_id" => "obs-#{i}",
              "padding" => String.duplicate("r", 1_142)
            }
          }
        },
        extra
      )
    end

    pending_auto_key = MailInteraction.key("ext-slack", "routine:pending-recent")
    fresh_under_1h_key = MailInteraction.key("ext-slack", "routine:fresh-30m")
    oldest_key = MailInteraction.key("ext-slack", "routine:obs-1")
    second_key = MailInteraction.key("ext-slack", "routine:obs-2")

    # 120 entries (<128) near 256 KB so adding one more exceeds 256 KB, all <3d old.
    entries =
      for i <- 1..118, into: %{} do
        {MailInteraction.key("ext-slack", "routine:obs-#{i}"),
         make_auto.(i, now - (125 - i) * 10 * @minute, %{})}
      end
      |> Map.put(
        pending_auto_key,
        make_auto.(999, now - 48 * hour, %{
          "pending" => %{"command" => %{"action" => "present", "automatic" => true}}
        })
      )
      |> Map.put(
        fresh_under_1h_key,
        make_auto.(998, now - 30 * @minute, %{})
      )

    assert byte_size(Jason.encode!(entries)) > 240_000
    assert byte_size(Jason.encode!(entries)) <= 256_000

    cmd = %{
      "action" => "present",
      "automatic" => true,
      "key" => MailInteraction.key("ext-slack", "routine:new-burst"),
      "request_id" => "req-burst",
      "account_id" => "ext-slack",
      "thread_id" => "routine:new-burst",
      "message_id" => "m-burst",
      "subject" => "New urgent reminder",
      "text" => String.duplicate("z", 4_000)
    }

    assert %{} =
             updated =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => entries}},
               @owner,
               cmd,
               now,
               "t1",
               protected_keys: MapSet.new()
             )

    out = MailInteraction.entries(updated)
    assert byte_size(Jason.encode!(out)) <= 256_000
    assert Map.has_key?(out, cmd["key"])
    assert Map.has_key?(out, pending_auto_key)
    assert Map.has_key?(out, fresh_under_1h_key)
    refute Map.has_key?(out, oldest_key)
    refute Map.has_key?(out, second_key)

    # Entries all <1h old cannot be evicted even under Tier-4.
    all_fresh =
      for i <- 1..128, into: %{} do
        {MailInteraction.key("ext-slack", "routine:f-#{i}"),
         make_auto.(i, now - 30 * @minute + i, %{"read" => %{"tool" => "recommendation.read"}})}
      end

    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => all_fresh}},
               @owner,
               cmd,
               now,
               "t2",
               protected_keys: MapSet.new()
             )
  end

  test "Tier-2 evicts abandoned >=14d automatic present pending entries while protecting dismiss, unmarked, recent, manual, and task-linked pending" do
    day = 24 * 60 * @minute
    now = 40 * day

    make_entry = fn thread, state, changed_at, extra ->
      Map.merge(
        %{
          "owner_id" => @owner,
          "account_id" => "ext-slack",
          "thread_id" => thread,
          "state" => state,
          "generation" => 1,
          "changed_at" => changed_at
        },
        extra
      )
    end

    old_auto_pending_present = MailInteraction.key("ext-slack", "old-auto-pending-present")
    old_auto_pending_dismiss = MailInteraction.key("ext-slack", "old-auto-pending-dismiss")
    old_auto_pending_unmarked = MailInteraction.key("ext-slack", "old-auto-pending-unmarked")
    recent_auto_pending = MailInteraction.key("ext-slack", "recent-auto-pending")
    old_manual_pending = MailInteraction.key("ext-slack", "old-manual-pending")
    old_auto_pending_task = MailInteraction.key("ext-slack", "old-auto-pending-task")

    entries =
      for i <- 1..122, into: %{} do
        {MailInteraction.key("ext-slack", "manual-recent-#{i}"),
         make_entry.("manual-recent-#{i}", "active", now - 2 * day + i, %{"automatic" => false})}
      end
      |> Map.put(
        old_auto_pending_present,
        make_entry.("old-auto-pending-present", "active", now - 25 * day, %{
          "automatic" => true,
          "pending" => %{"command" => %{"action" => "present", "automatic" => true}}
        })
      )
      |> Map.put(
        old_auto_pending_dismiss,
        make_entry.("old-auto-pending-dismiss", "handled", now - 20 * day, %{
          "automatic" => true,
          "pending" => %{
            "command" => %{
              "action" => "handled",
              "key" => old_auto_pending_dismiss,
              "request_id" => "card-dismiss:msg-1",
              "generation" => 1,
              "resolution" => %{"dismissed" => true, "kind" => "card_dismissed"}
            }
          }
        })
      )
      |> Map.put(
        old_auto_pending_unmarked,
        make_entry.("old-auto-pending-unmarked", "active", now - 25 * day, %{
          "automatic" => true,
          "pending" => %{"command" => %{"action" => "present"}}
        })
      )
      |> Map.put(
        recent_auto_pending,
        make_entry.("recent-auto-pending", "active", now - 5 * day, %{
          "automatic" => true,
          "pending" => %{"command" => %{"action" => "present", "automatic" => true}}
        })
      )
      |> Map.put(
        old_manual_pending,
        make_entry.("old-manual-pending", "active", now - 30 * day, %{
          "automatic" => false,
          "pending" => %{"command" => %{"action" => "present", "automatic" => false}}
        })
      )
      |> Map.put(
        old_auto_pending_task,
        make_entry.("old-auto-pending-task", "active", now - 30 * day, %{
          "automatic" => true,
          "task_id" => "tsk_live",
          "pending" => %{"command" => %{"action" => "present", "automatic" => true}}
        })
      )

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

    assert %{} =
             conv1 =
             MailInteraction.reserve(
               %{"metadata" => %{"mail_interactions" => entries}},
               @owner,
               cmd.("new-1"),
               now,
               "t1",
               protected_keys: MapSet.new()
             )

    e1 = MailInteraction.entries(conv1)
    refute Map.has_key?(e1, old_auto_pending_present)
    assert Map.has_key?(e1, old_auto_pending_dismiss)
    assert Map.has_key?(e1, old_auto_pending_unmarked)
    assert Map.has_key?(e1, recent_auto_pending)
    assert Map.has_key?(e1, old_manual_pending)
    assert Map.has_key?(e1, old_auto_pending_task)

    # All remaining entries are protected: recent manual, interrupted manual dismiss on an
    # automatic card, unmarked pending present, recent automatic present pending, old manual
    # pending, and active task-linked pending.
    assert {:error, :mail_tracking_capacity} =
             MailInteraction.reserve(conv1, @owner, cmd.("new-2"), now + 1, "t2",
               protected_keys: MapSet.new()
             )
  end

  test "plan enforces stale generation and handled state and ignores legacy budget metadata" do
    now = 1_000_000_000
    conversation = present(%{"metadata" => %{}}, "t1", "high", now)
    key = MailInteraction.key("internal", "t1")

    # Legacy pre-upgrade spend arrays in metadata do not block new automatic handoffs.
    with_legacy =
      put_in(conversation, ["metadata", "proactive"], %{
        @owner => %{
          "sent_at" => List.duplicate(now - @minute, 16),
          "notified_at" => List.duplicate(now - @minute, 8)
        }
      })

    assert {:ok, %{"generation" => 1, "automatic" => true}} =
             MailInteraction.plan(
               with_legacy,
               @owner,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "key" => MailInteraction.key("internal", "t2"),
                 "request_id" => "legacy-present",
                 "account_id" => "internal",
                 "thread_id" => "t2",
                 "message_id" => "m2",
                 "text" => "Allowed despite legacy arrays"
               },
               now
             )

    # Stale generation on automatic present/notify reports :mail_source_changed.
    assert {:error, :mail_source_changed} =
             MailInteraction.plan(
               with_legacy,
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

    # Disabling automatic messages blocks pending automatic notify while preserving
    # exact replay, renotify idempotency, and explicit (automatic: false) reminders.
    %{} =
      disabled =
      MailInteraction.configure(conversation, @owner, false, "off-mid-turn", "t2")

    assert {:error, :proactive_disabled} =
             MailInteraction.plan(
               disabled,
               @owner,
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "notify-while-disabled",
                 "reason" => "deliver"
               },
               now + 100
             )

    # If notify already committed before disable, exact replay and renotify stay idempotent.
    notified_conv =
      MailInteraction.reserve(
        conversation,
        @owner,
        %{
          "action" => "notify",
          "key" => key,
          "generation" => 1,
          "request_id" => "notify-before-off",
          "reason" => "deliver"
        },
        now + 50,
        "t1"
      )
      |> then(fn reserved ->
        entry = MailInteraction.entries(reserved)[key]
        MailInteraction.commit(reserved, key, Map.delete(entry, "pending"), "t1")
      end)

    %{} =
      disabled_after_notify =
      MailInteraction.configure(notified_conv, @owner, false, "off-after-notify", "t2")

    assert {:ok, :unchanged} =
             MailInteraction.plan(
               disabled_after_notify,
               @owner,
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "notify-before-off",
                 "reason" => "deliver"
               },
               now + 70
             )

    assert {:ok, :unchanged} =
             MailInteraction.plan(
               disabled_after_notify,
               @owner,
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "renotify-after-off",
                 "reason" => "deliver again"
               },
               now + 80
             )

    # Explicit (non-automatic) reminders still notify while automatic messages are off.
    explicit_key = MailInteraction.key("internal", "explicit-1")

    explicit_conv =
      MailInteraction.reserve(
        disabled,
        @owner,
        %{
          "action" => "present",
          "automatic" => false,
          "key" => explicit_key,
          "request_id" => "explicit-present",
          "account_id" => "internal",
          "thread_id" => "explicit-1",
          "message_id" => "em1",
          "text" => "User scheduled reminder"
        },
        now + 120,
        "t3"
      )
      |> then(fn reserved ->
        entry = MailInteraction.entries(reserved)[explicit_key]
        MailInteraction.commit(reserved, explicit_key, Map.delete(entry, "pending"), "t3")
      end)

    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             MailInteraction.plan(
               explicit_conv,
               @owner,
               %{
                 "action" => "notify",
                 "key" => explicit_key,
                 "generation" => 1,
                 "request_id" => "explicit-notify",
                 "reason" => "due"
               },
               now + 130
             )

    assert {:error, :mail_source_changed} =
             MailInteraction.plan(
               with_legacy,
               @owner,
               %{
                 "action" => "notify",
                 "key" => key,
                 "generation" => 999,
                 "request_id" => "stale-notify"
               },
               now
             )

    # Mark t1 handled, then re-present the same message_id -> :mail_source_handled.
    handled = decide(with_legacy, "t1", "handled", "h-1", now)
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

  test "a quiet-hours snooze keeps the reminder's own reason and leaves with the snooze" do
    now = 1_796_640_000_000
    key = MailInteraction.key("ca_gmail", "quiet-cause")

    snooze = fn conversation, generation, attrs ->
      command =
        Map.merge(
          %{
            "action" => "snooze",
            "key" => key,
            "generation" => generation,
            "request_id" => "snooze-#{generation}",
            "run_at" => now + 60 * @minute
          },
          attrs
        )

      run(conversation, now, command)
    end

    entry = &MailInteraction.entries(&1)[key]

    reminder =
      %{"metadata" => %{}}
      |> run(now, %{
        "action" => "present",
        "automatic" => true,
        "key" => key,
        "request_id" => "present-0",
        "account_id" => "ca_gmail",
        "thread_id" => "quiet-cause",
        "message_id" => "m-1",
        "subject" => "Contract",
        "text" => "Please sign"
      })
      |> snooze.(1, %{"reason" => "Ask again before the launch"})

    refute MailInteraction.quiet_snooze?(entry.(reminder))

    quiet = snooze.(reminder, 2, %{"snooze_cause" => "quiet_hours"})
    assert MailInteraction.quiet_snooze?(entry.(quiet))
    assert MailInteraction.followup_reason(entry.(quiet)) == "Ask again before the launch"

    # Linking a Task keeps the pending recheck, so it keeps its cause too.
    linked =
      run(quiet, now, %{
        "action" => "link_task",
        "key" => key,
        "generation" => 3,
        "request_id" => "link-3",
        "task_id" => "conv_1"
      })

    assert MailInteraction.quiet_snooze?(entry.(linked))

    manual = snooze.(quiet, 3, %{})
    refute Map.has_key?(entry.(manual), "snooze_cause")
    assert MailInteraction.followup_reason(entry.(manual)) == "Ask again before the launch"

    handled =
      run(quiet, now, %{
        "action" => "handled",
        "key" => key,
        "generation" => 3,
        "request_id" => "handled-3"
      })

    refute Map.has_key?(entry.(handled), "snooze_cause")

    # Rows stored before `snooze_cause` carry the code in place of the reason.
    legacy = %{
      "state" => "snoozed",
      "followup_reason" => "quiet_hours",
      "request_id" => "quiet:sch_1"
    }

    assert MailInteraction.quiet_snooze?(legacy)
    refute MailInteraction.quiet_snooze?(%{legacy | "request_id" => "manual-1"})
    assert MailInteraction.followup_reason(legacy) == nil
  end

  test "close_advice transitions a notified active automatic entry to handled once and rejects ineligible entries" do
    now = 1_796_640_000_000
    key = MailInteraction.key("ca_outlook", "testflight-105")
    conv = %{"metadata" => %{}}

    # Create a notified signal matter.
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

    conv =
      conv
      |> run(now - 19 * @minute, %{
        "action" => "notify",
        "key" => key,
        "generation" => 1,
        "request_id" => "notify-tf-105",
        "reason" => "Delivered release blocker fix"
      })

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

    closed = run(conv, now, close_cmd)
    entry = MailInteraction.entries(closed)[key]
    assert entry["state"] == "handled"
    assert entry["generation"] == 2
    assert entry["resolution"]["advice_closed"] == true
    assert entry["resolution"]["target"]["version"] == [1, 0, 6]
    assert entry["resolution"]["target"]["build"] == 27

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

  test "direct_message flag persists across updates and 7-day compaction preserves dismissed resolution" do
    day = 24 * 60 * @minute
    now = 20 * day
    dm_key = MailInteraction.key("ca_feishu", "p2p-thread-1")
    dismissed_key = MailInteraction.key("ca_gh", "pr-dismissed-1")

    conv1 =
      run(%{"metadata" => %{}}, now - 10 * day, %{
        "action" => "present",
        "automatic" => true,
        "direct_message" => true,
        "key" => dm_key,
        "request_id" => "req-dm-present",
        "account_id" => "ca_feishu",
        "channel" => "feishu",
        "thread_id" => "p2p-thread-1",
        "message_id" => "m-dm-1",
        "text" => "Direct message from colleague"
      })

    assert MailInteraction.entries(conv1)[dm_key]["direct_message"] == true

    conv2 =
      run(conv1, now - 10 * day + @minute, %{
        "action" => "notify",
        "key" => dm_key,
        "generation" => 1,
        "request_id" => "req-dm-notify",
        "reason" => "DM notify"
      })

    assert MailInteraction.entries(conv2)[dm_key]["direct_message"] == true

    conv3 =
      run(conv2, now - 10 * day + 2 * @minute, %{
        "action" => "present",
        "automatic" => true,
        "key" => dismissed_key,
        "request_id" => "req-dism-present",
        "account_id" => "ca_gh",
        "channel" => "github",
        "thread_id" => "pr-dismissed-1",
        "message_id" => "m-dism-1",
        "text" => "Noisy PR update"
      })

    conv4 =
      run(conv3, now - 10 * day + 3 * @minute, %{
        "action" => "handled",
        "key" => dismissed_key,
        "generation" => 1,
        "request_id" => "req-dism-handle",
        "resolution" => %{"kind" => "card_dismissed", "reason" => "user dismissed"}
      })

    # Trigger compaction > 7 days later (day 10 -> now)
    conv5 =
      run(conv4, now, %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("ca_gh", "trigger-compact"),
        "request_id" => "req-trigger-compact",
        "account_id" => "ca_gh",
        "thread_id" => "trigger-compact",
        "message_id" => "m-trigger",
        "text" => "Trigger compaction"
      })

    entries5 = MailInteraction.entries(conv5)
    assert entries5[dm_key]["direct_message"] == true
    assert entries5[dismissed_key]["state"] == "handled"
    assert entries5[dismissed_key]["resolution"] == %{"dismissed" => true}

    # Re-compacting again preserves %{"dismissed" => true} map (never nil or bare string)
    conv6 =
      run(conv5, now + @minute, %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("ca_gh", "trigger-compact-2"),
        "request_id" => "req-trigger-compact-2",
        "account_id" => "ca_gh",
        "thread_id" => "trigger-compact-2",
        "message_id" => "m-trigger-2",
        "text" => "Trigger second compaction"
      })

    assert MailInteraction.entries(conv6)[dismissed_key]["resolution"] == %{"dismissed" => true}
  end

  test "human moment entries never qualify for reserve, retain metadata across compaction, and recently_ended_quiet_window detects multi-day returns" do
    now = 1_750_000_000_000
    day = 24 * 60 * 60 * 1000
    key = MailInteraction.key("ca_cal", "cal:birthday-1")
    flight_key = MailInteraction.key("ca_cal", "cal:flight-1")
    flight_at_ms = now - 9 * day

    refute MailInteraction.reserve_eligible?(
             Map.put(due_in(now, @minute), "moment", "celebration"),
             now
           )

    refute MailInteraction.reserve_eligible?(
             Map.put(due_in(now, @minute), "moment", "transition"),
             now
           )

    presented =
      run(%{"metadata" => %{}}, now - 10 * day, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "pool" => "ordinary",
        "assessment" => %{
          "role" => "calendar",
          "link" => "named",
          "moment" => "celebration",
          "moment_key" => "birthday",
          "event_date" => "2026-12-28",
          "reversible" => true
        },
        "key" => key,
        "request_id" => "check:bday-1",
        "account_id" => "ca_cal",
        "thread_id" => "cal:birthday-1",
        "message_id" => "m-bday-1",
        "text" => "Happy birthday"
      })
      |> run(now - 10 * day + 1_000, %{
        "action" => "present",
        "automatic" => true,
        "urgency" => "high",
        "pool" => "ordinary",
        "assessment" => %{
          "role" => "calendar",
          "link" => "account",
          "moment" => "transition",
          "moment_key" => "flight_nrt",
          "event_date" => "2026-12-29",
          "event_at_ms" => flight_at_ms,
          "reversible" => true
        },
        "key" => flight_key,
        "request_id" => "check:flight-1",
        "account_id" => "ca_cal",
        "thread_id" => "cal:flight-1",
        "message_id" => "m-flight-1",
        "text" => "Flight tomorrow"
      })

    handled =
      presented
      |> run(now - 10 * day + @minute, %{
        "action" => "handled",
        "key" => key,
        "generation" => 1,
        "request_id" => "req-bday-handled",
        "resolution" => "thanked"
      })
      |> run(now - 10 * day + 2 * @minute, %{
        "action" => "handled",
        "key" => flight_key,
        "generation" => 1,
        "request_id" => "req-flight-handled",
        "resolution" => "acknowledged"
      })

    handled_entry = MailInteraction.entries(handled)[key]
    assert handled_entry["assessment"]["moment"] == "celebration"
    assert handled_entry["assessment"]["moment_key"] == "birthday"
    assert handled_entry["assessment"]["event_date"] == "2026-12-28"

    # Trigger >7d stale compaction via a subsequent entry update.
    compacted =
      run(handled, now, %{
        "action" => "present",
        "automatic" => false,
        "key" => MailInteraction.key("ca_cal", "trigger-stale-compact"),
        "request_id" => "req-stale-compact",
        "account_id" => "ca_cal",
        "thread_id" => "trigger-stale-compact",
        "message_id" => "m-trigger",
        "text" => "Trigger"
      })

    stale_entry = MailInteraction.entries(compacted)[key]
    assert stale_entry["assessment"]["moment"] == "celebration"
    assert stale_entry["assessment"]["moment_key"] == "birthday"
    assert stale_entry["assessment"]["event_date"] == "2026-12-28"

    stale_flight = MailInteraction.entries(compacted)[flight_key]
    assert stale_flight["assessment"]["moment"] == "transition"
    assert stale_flight["assessment"]["moment_key"] == "flight_nrt"
    assert stale_flight["assessment"]["event_at_ms"] == flight_at_ms

    # recently_ended_quiet_window returns a >=36h window that ended within 24h
    # (covering e.g. Sunday noon end -> Monday 09:00 brief), and ignores active or older windows.
    ended_from = now - 3 * day
    ended_until = now - 21 * 3_600_000

    conv_with_qw =
      MailInteraction.configure_quiet_window(
        %{"metadata" => %{}},
        @owner,
        %{"from_ms" => ended_from, "until_ms" => ended_until, "reason" => "Vacation"},
        ended_from - 1_000
      )

    assert %{"reason" => "Vacation", "duration_hours" => 51} =
             MailInteraction.recently_ended_quiet_window(conv_with_qw, @owner, now)

    assert is_nil(
             MailInteraction.recently_ended_quiet_window(
               conv_with_qw,
               @owner,
               ended_until - 60_000
             )
           )

    assert is_nil(
             MailInteraction.recently_ended_quiet_window(
               conv_with_qw,
               @owner,
               ended_until + 25 * 3_600_000
             )
           )
  end
end
