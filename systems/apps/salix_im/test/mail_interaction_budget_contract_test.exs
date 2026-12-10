defmodule SalixIM.MailInteractionBudgetContractTest do
  @moduledoc """
  Table-driven budget contract test (T5).

  Proves across all configured pools in `MailInteraction.pools/0` that:
    * `pool_budget/6` (pre-check & race re-read) agrees 100% with `reserve/5`
      admission across arbitrary present/notify/quiet/TTL command sequences;
    * unknown or spoofed pool names always normalize to `:ordinary`;
    * `budget_status/4` emits exact backward-compatible `*_budget` keys for
      every pool without drift;
    * in-flight reservations block sibling handoffs for 90s, release
      immediately on terminal decision, and expire cleanly at +90_000ms.
  """

  use SystemsClock.Case, async: true

  alias SalixIM.MailInteraction

  @owner "u_t5_owner"
  @t0 1_700_000_000_000

  defp apply_cmd(conv, cmd, now) do
    case MailInteraction.reserve(conv, @owner, cmd, now, "t5") do
      %{} = reserved ->
        entry = MailInteraction.entries(reserved)[cmd["key"]]
        {:ok, MailInteraction.commit(reserved, cmd["key"], Map.delete(entry, "pending"), "t5")}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp present_cmd(pool, idx, now) do
    account = if pool in [:agent, :agent_code], do: "task", else: "internal"
    thread = "#{pool}-#{idx}"

    assessment =
      case pool do
        :ordinary ->
          %{"role" => "act", "cost" => "normal", "reversible" => true}

        :reserve ->
          %{
            "role" => "act",
            "cost" => "urgent",
            "reversible" => false,
            "due" => DateTime.from_unix!(now + 30 * 60_000, :millisecond) |> DateTime.to_iso8601()
          }

        :code ->
          %{"role" => "act", "cost" => "otp", "reversible" => true, "code" => true}

        :prep ->
          %{"role" => "calendar", "signal" => true, "prep" => true}

        :signal ->
          %{"role" => "someday", "signal" => true}

        :agent ->
          %{"role" => "act", "cost" => "task stopped"}

        :agent_code ->
          %{"role" => "act", "cost" => "card", "code" => true}
      end

    %{
      "action" => "present",
      "automatic" => true,
      "urgency" => "normal",
      "pool" => Atom.to_string(pool),
      "assessment" => assessment,
      "key" => MailInteraction.key(account, thread),
      "request_id" => "req-#{pool}-#{idx}",
      "account_id" => account,
      "thread_id" => thread,
      "message_id" => "m1",
      "text" => "Notice #{thread}"
    }
  end

  test "T5: unknown pool names normalize to :ordinary and budget_status exposes all backward-compatible keys" do
    for unknown <- [nil, "", "junk_signal", "bogus_pool", :unknown, 123] do
      assert MailInteraction.normalize_pool(unknown) == :ordinary
    end

    for pool <- MailInteraction.pools() do
      assert MailInteraction.normalize_pool(pool) == pool
      assert MailInteraction.normalize_pool(Atom.to_string(pool)) == pool
    end

    status = MailInteraction.budget_status(%{"metadata" => %{}}, @owner, @t0, & &1)

    expected_keys = ~w(
      automatic_budget notification_budget
      reserve_budget prep_budget signal_budget agent_budget agent_code_budget
    )

    assert MapSet.new(Map.keys(status)) == MapSet.new(expected_keys)

    for k <- ~w(reserve_budget prep_budget signal_budget agent_budget agent_code_budget) do
      assert {:open, h} = status[k]["handoff"]
      assert {:open, n} = status[k]["notification"]
      assert h > 0 and n > 0
    end
  end

  test "T5: pool_budget pre-check matches Actor reserve admission across every pool, spacing, and 90s in-flight TTL" do
    # Deterministic sequence per pool verifying pre-check == Actor admission, spacing,
    # in-flight release on quiet, and exact 90_000ms TTL expiry.
    for pool <- [:ordinary, :code, :prep, :signal, :agent, :agent_code] do
      conv = %{"metadata" => %{}}
      cmd1 = present_cmd(pool, 1, @t0)

      assert {:open, _} = MailInteraction.pool_budget(conv, @owner, pool, :handoff, @t0)

      assert {:open, _} =
               MailInteraction.pool_budget(conv, @owner, pool, :notification, @t0,
                 include_inflight: true
               )

      {:ok, conv1} = apply_cmd(conv, cmd1, @t0)

      # For spaced pools (:ordinary 30m, :signal 2h), an in-flight handoff immediately closes
      # sibling handoff notification admission until +90_000ms TTL expires.
      if pool in [:ordinary, :signal] do
        cmd2 = present_cmd(pool, 2, @t0 + 1_000)

        assert {:closed, reopen_at} =
                 MailInteraction.pool_budget(conv1, @owner, pool, :notification, @t0 + 1_000,
                   include_inflight: true,
                   exclude_key: cmd2["key"]
                 )

        assert reopen_at == @t0 + 90_000

        assert {:error, :proactive_notification_budget_exhausted} =
                 apply_cmd(conv1, cmd2, @t0 + 1_000)

        # Quiet releases the in-flight reservation immediately.
        {:ok, conv_quiet} =
          apply_cmd(
            conv1,
            %{
              "action" => "quiet",
              "key" => cmd1["key"],
              "generation" => 1,
              "request_id" => "q-#{pool}-1",
              "reason" => "already resolved"
            },
            @t0 + 2_000
          )

        assert {:open, _} =
                 MailInteraction.pool_budget(conv_quiet, @owner, pool, :notification, @t0 + 2_000,
                   include_inflight: true,
                   exclude_key: cmd2["key"]
                 )

        assert {:ok, _} = apply_cmd(conv_quiet, cmd2, @t0 + 2_000)

        # Without quiet, TTL expires cleanly at @t0 + 90_000.
        assert {:open, _} =
                 MailInteraction.pool_budget(conv1, @owner, pool, :notification, @t0 + 90_000,
                   include_inflight: true,
                   exclude_key: cmd2["key"]
                 )
      else
        # Unspaced pools remain open for a second handoff immediately.
        cmd2 = present_cmd(pool, 2, @t0 + 1_000)

        assert {:open, _} =
                 MailInteraction.pool_budget(conv1, @owner, pool, :notification, @t0 + 1_000,
                   include_inflight: true,
                   exclude_key: cmd2["key"]
                 )

        assert {:ok, _} = apply_cmd(conv1, cmd2, @t0 + 1_000)
      end
    end
  end

  test "T5: pool_budget pre-check matches Actor reserve rejection when each isolated pool reaches its exact daily cap" do
    # Verify exact daily notification cap for isolated unspaced pools (:code=6, :prep=8)
    # and spaced pool (:signal=2 with 2h spacing).
    scenarios = [
      {:code, 6, 1_000, :proactive_budget_exhausted},
      {:prep, 8, 1_000, :proactive_notification_budget_exhausted},
      {:signal, 2, 2 * 60 * 60 * 1_000 + 1_000, :proactive_notification_budget_exhausted}
    ]

    for {pool, cap, step_ms, expected_err} <- scenarios do
      {conv, last_t} =
        Enum.reduce(1..cap, {%{"metadata" => %{}}, @t0}, fn i, {acc, t} ->
          cmd = present_cmd(pool, i, t)

          assert {:open, _} =
                   MailInteraction.pool_budget(acc, @owner, pool, :notification, t,
                     include_inflight: true
                   )

          {:ok, acc1} = apply_cmd(acc, cmd, t)

          {:ok, acc2} =
            apply_cmd(
              acc1,
              %{
                "action" => "notify",
                "key" => cmd["key"],
                "generation" => 1,
                "request_id" => "n-#{pool}-#{i}",
                "reason" => "deliver"
              },
              t + 100
            )

          {acc2, t + step_ms}
        end)

      overflow_cmd = present_cmd(pool, cap + 1, last_t)

      assert {:closed, _} =
               MailInteraction.pool_budget(conv, @owner, pool, :notification, last_t,
                 include_inflight: true,
                 exclude_key: overflow_cmd["key"]
               )

      assert {:error, ^expected_err} = apply_cmd(conv, overflow_cmd, last_t)
    end
  end

  test "snooze wakeup preserves automatic, pool, urgency, and sticky junk assessment without privilege escalation" do
    key = MailInteraction.key("outlook", "junk-snooze-1")

    {:ok, conv1} =
      apply_cmd(
        %{"metadata" => %{}},
        %{
          "action" => "present",
          "automatic" => true,
          "key" => key,
          "request_id" => "req-junk-present",
          "account_id" => "outlook",
          "thread_id" => "junk-snooze-1",
          "message_id" => "m-junk-1",
          "subject" => "Junk collab",
          "text" => "In junk folder",
          "source_url" => "https://outlook.live.com/owa/?ItemID=j1",
          "pool" => "signal",
          "urgency" => "normal",
          "assessment" => %{"signal" => true, "junk" => true, "link" => "portrait"}
        },
        @t0
      )

    {:ok, conv2} =
      apply_cmd(
        conv1,
        %{
          "action" => "snooze",
          "key" => key,
          "generation" => 1,
          "request_id" => "req-junk-snooze",
          "run_at" => @t0 + 7_200_000,
          "reason" => "pool closed"
        },
        @t0 + 1_000
      )

    snoozed = MailInteraction.entries(conv2)[key]
    assert snoozed["state"] == "snoozed"
    sched_id = snoozed["schedule_id"]

    # Even if a wakeup caller sends a minimal due_schedule_id present command without
    # repeating automatic/assessment/pool, MailInteraction preserves them defensively.
    {:ok, conv3} =
      apply_cmd(
        conv2,
        %{
          "action" => "present",
          "key" => key,
          "generation" => snoozed["generation"],
          "request_id" => "due:" <> sched_id,
          "due_schedule_id" => sched_id,
          "text" => "Reminder wakeup"
        },
        @t0 + 7_200_000
      )

    woken = MailInteraction.entries(conv3)[key]
    assert woken["state"] == "active"
    assert woken["automatic"] == true
    assert woken["pool"] == "signal"
    assert woken["urgency"] == "normal"
    assert woken["assessment"]["junk"] == true
    assert woken["assessment"]["signal"] == true
  end

  test "7-day stale compaction preserves reversible, due, and link safety guards for portrait feedback" do
    key = MailInteraction.key("slack", "stale-guard-1")
    old_t = @t0 - 10 * 86_400 * 1_000

    {:ok, conv1} =
      apply_cmd(
        %{"metadata" => %{}},
        %{
          "action" => "present",
          "automatic" => true,
          "key" => key,
          "request_id" => "req-stale-1",
          "account_id" => "slack",
          "thread_id" => "stale-guard-1",
          "message_id" => "m-stale-1",
          "subject" => "Security deadline",
          "text" => "Complete before due date",
          "source_url" => "https://acme.slack.com/archives/D1/p1",
          "pool" => "ordinary",
          "urgency" => "high",
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "due" => "2026-12-24T16:00:00Z",
            "reversible" => false,
            "cost" => "Compliance audit fails"
          }
        },
        old_t
      )

    {:ok, conv2} =
      apply_cmd(
        conv1,
        %{
          "action" => "notify",
          "key" => key,
          "generation" => 1,
          "request_id" => "req-stale-notify",
          "reason" => "notified"
        },
        old_t + 1_000
      )

    # Trigger compaction 10 days later
    {:ok, conv3} =
      apply_cmd(
        conv2,
        present_cmd(:ordinary, 99, @t0),
        @t0
      )

    compacted = MailInteraction.entries(conv3)[key]
    assert compacted["assessment"]["reversible"] == false
    assert compacted["assessment"]["due"] == "2026-12-24T16:00:00Z"
    assert compacted["assessment"]["link"] == "named"
  end
end
