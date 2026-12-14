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

  And for desktop T/R proposals (T7), kept apart in `proactive_tr`
  (`tr_entries/1`), that:
    * a T/R write leaves Home's matters (`mail_interactions`) byte for byte,
      full by count or by bytes;
    * a delivered T/R proposal (`tr_propose`, `tr_claim`) and the Router's
      ordinary notifications (`reserve/5` then `notify`) draw on one
      `:ordinary` notification budget, in-flight reservations included, in any
      interleaving: never more than its daily cap, and `pool_budget/6` agrees
      with every admission;
    * one owner keeps at most `tr_max_entries/0` first-round proposals never
      shown (`tr_unseen_first_round?/1`), evicting those without a draft
      first; `proactive_tr` keeps at most 64 proposals and 64 KB, evicting
      unshown, then settled, then 14-day stale ones, never a fresh shown,
      reopened or accepted one;
    * linking a Task settles a proposal, and a root observed after its
      proposal went has a new intent epoch, so an old accept is refused;
    * a proposal row in `mail_interactions` from before the split holds no
      Home room, and a command it left pending finishes only by its replay;
    * a settled proposal keeps only its anchor (at most 256 bytes) and the keys
      of its mutual ticket edges, so its size stays bounded across reopen and
      dismissal cycles.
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
    for pool <- [:ordinary, :reserve, :code, :prep, :signal, :agent, :agent_code] do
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
    # Verify exact daily notification cap for isolated unspaced pools (:reserve=4, :code=6, :prep=8)
    # and spaced pools (:ordinary=8 with 10m spacing, :signal=2 with 2h spacing).
    scenarios = [
      {:ordinary, 8, 10 * 60 * 1_000 + 1_000, :proactive_notification_budget_exhausted},
      {:reserve, 4, 1_000, :proactive_notification_budget_exhausted},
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

  describe "T7 (salix_im): desktop T/R proposals live apart from Home's matters and share its budget" do
    defp tr_cmd(action, root, extra) do
      Map.merge(
        %{
          "action" => action,
          "key" => MailInteraction.tr_key(root),
          "root_key" => root,
          "anchor" => "acme/api/issues/#{root}",
          "title" => "Discussion #{root}",
          "request_id" => "tr-#{action}-#{root}",
          "evidence_rev" => "ev1:#{root}"
        },
        extra
      )
    end

    # A command names the proposal's current intent epoch unless the test gives one, and a link its
    # current delegate request id.
    defp tr!(conv, action, root, now, extra \\ %{}) do
      extra = Map.put_new(extra, "intent_epoch", epoch(conv, root))

      extra =
        if action == "tr_link_task",
          do:
            Map.put_new(extra, "delegate_request_id", tr_value(conv, root)["delegate_request_id"]),
          else: extra

      case MailInteraction.tr_apply(conv, @owner, tr_cmd(action, root, extra), now, "t7") do
        %{} = next -> {:ok, next}
        {:error, reason} -> {:error, reason}
      end
    end

    defp ok!({:ok, conv}), do: conv

    defp tr_value(conv, root), do: MailInteraction.tr_entries(conv)[MailInteraction.tr_key(root)]
    defp epoch(conv, root), do: (tr_value(conv, root) || %{})["message_id"]
    defp mail_store(conv), do: get_in(conv, ["metadata", "mail_interactions"]) || %{}

    # The proposal of `root` gone, however it went: from either store.
    defp tr_forget(conv, root) do
      key = MailInteraction.tr_key(root)

      update_in(conv, ["metadata"], fn metadata ->
        Map.new(metadata, fn
          {name, %{} = values} when name in ~w(mail_interactions proactive_tr) ->
            {name, Map.delete(values, key)}

          other ->
            other
        end)
      end)
    end

    defp owner_tr_entries(conv) do
      conv
      |> MailInteraction.tr_entries()
      |> Map.values()
      |> Enum.filter(&(&1["owner_id"] == @owner))
    end

    # What the per-owner cap counts: first-round proposals the owner was never shown.
    defp unseen_first_round(conv),
      do: conv |> owner_tr_entries() |> Enum.filter(&MailInteraction.tr_unseen_first_round?/1)

    defp observe_all!(conv, roots, t0) do
      roots
      |> Enum.with_index(1)
      |> Enum.reduce(conv, fn {root, i}, conv ->
        assert {:ok, next} = tr!(conv, "tr_observe", root, t0 + i), root
        assert length(unseen_first_round(next)) <= MailInteraction.tr_max_entries(), root
        next
      end)
    end

    # A manual Home matter of the owner, active and changed at `changed_at`.
    defp home_entry(thread, changed_at, extra \\ %{}) do
      {MailInteraction.key("internal", thread),
       Map.merge(
         %{
           "owner_id" => @owner,
           "account_id" => "internal",
           "thread_id" => thread,
           "message_id" => "m1",
           "state" => "active",
           "generation" => 1,
           "changed_at" => changed_at
         },
         extra
       )}
    end

    defp home_present(thread, extra \\ %{}) do
      Map.merge(
        %{
          "action" => "present",
          "automatic" => false,
          "key" => MailInteraction.key("internal", thread),
          "request_id" => "req-#{thread}",
          "account_id" => "internal",
          "thread_id" => thread,
          "message_id" => "m1",
          "text" => "Home #{thread}"
        },
        extra
      )
    end

    defp with_entries(entries), do: %{"metadata" => %{"mail_interactions" => Map.new(entries)}}

    # `n` Home matters whose store is exactly `bytes` long.
    defp home_of_bytes(n, bytes, changed_at) do
      entries = fn pad ->
        for i <- 1..n do
          length = div(pad, n) + if(i == 1, do: rem(pad, n), else: 0)
          home_entry("big-#{i}", changed_at + i, %{"subject" => String.duplicate("s", length)})
        end
        |> with_entries()
      end

      conv = entries.(bytes - byte_size(Jason.encode!(mail_store(entries.(0)))))
      assert byte_size(Jason.encode!(mail_store(conv))) == bytes
      conv
    end

    # A desktop T/R proposal written before proposals moved to `proactive_tr`, in Home's store.
    defp pre_split(root, changed_at, extra) do
      {MailInteraction.tr_key(root),
       Map.merge(
         %{
           "owner_id" => @owner,
           "account_id" => "proactive_root",
           "thread_id" => root,
           "message_id" => "e1",
           "state" => "active",
           "automatic" => true,
           "generation" => 3,
           "changed_at" => changed_at,
           "tr" => %{"anchor" => "acme/api/issues/#{root}", "reopens" => 0}
         },
         extra
       )}
    end

    # The proposal of `root` in each state, made from an observed one.
    defp proposal(template, root, kind, changed_at) do
      epoch = "ep_" <> root

      value =
        Map.merge(template, %{
          "thread_id" => root,
          "message_id" => epoch,
          "changed_at" => changed_at
        })

      tr = value["tr"]

      value =
        case kind do
          :unseen ->
            value

          :shown ->
            Map.put(value, "tr", Map.put(tr, "delivered", epoch))

          :reopened ->
            Map.put(value, "tr", Map.put(tr, "reopens", 1))

          :accepted ->
            Map.put(value, "acceptance_receipt", %{"intent_epoch" => epoch, "lane" => "T"})

          :handled ->
            value |> Map.put("state", "handled") |> Map.put("tr", Map.put(tr, "dismissed", epoch))

          :stale ->
            Map.put(value, "tr", Map.put(tr, "delivered", epoch))
        end

      {MailInteraction.tr_key(root), value}
    end

    defp template(now) do
      {:ok, conv} = tr!(%{"metadata" => %{}}, "tr_observe", "template", now)
      tr_value(conv, "template")
    end

    defp with_proposals(proposals), do: %{"metadata" => %{"proactive_tr" => Map.new(proposals)}}
    defp tr_keys(conv), do: conv |> MailInteraction.tr_entries() |> Map.keys() |> MapSet.new()

    defp tr_bytes(conv),
      do: conv |> MailInteraction.tr_entries() |> Jason.encode!() |> byte_size()

    test "T7: T/R deliveries and Router notifications never exceed one :ordinary cap together" do
      # Every interleaving of nine deliveries, 11 minutes apart (past the 10-minute spacing): the ordinary
      # notification cap is 8, whoever spends it.
      for pattern <- 0..(2 ** 9 - 1) do
        kinds =
          for bit <- 0..8,
              do: if(Bitwise.band(pattern, Bitwise.bsl(1, bit)) == 0, do: :tr, else: :router)

        {_conv, admitted} =
          kinds
          |> Enum.with_index(1)
          |> Enum.reduce({%{"metadata" => %{}}, []}, fn {kind, i}, {conv, admitted} ->
            t = @t0 + i * 11 * 60_000

            precheck =
              MailInteraction.pool_budget(conv, @owner, :ordinary, :notification, t,
                include_inflight: true
              )

            result =
              case kind do
                :tr ->
                  root = "r#{pattern}-#{i}"

                  with {:ok, observed} <- tr!(conv, "tr_observe", root, t),
                       do: tr!(observed, "tr_propose", root, t)

                :router ->
                  cmd = present_cmd(:ordinary, i, t)

                  with {:ok, reserved} <- apply_cmd(conv, cmd, t) do
                    apply_cmd(
                      reserved,
                      %{
                        "action" => "notify",
                        "key" => cmd["key"],
                        "generation" => 1,
                        "request_id" => "n-#{pattern}-#{i}",
                        "reason" => "deliver"
                      },
                      t + 100
                    )
                  end
              end

            case result do
              {:ok, next} ->
                assert {:open, _} = precheck, "pattern #{pattern} step #{i}"
                {next, [kind | admitted]}

              {:error, :proactive_notification_budget_exhausted} ->
                assert {:closed, _} = precheck, "pattern #{pattern} step #{i}"
                {conv, admitted}

              {:error, reason} ->
                flunk("pattern #{pattern} step #{i}: #{inspect(reason)}")
            end
          end)

        assert length(admitted) == 8, "pattern #{pattern}"
      end
    end

    test "T7: a Router handoff in flight holds the ordinary budget against a T/R delivery until it settles or expires" do
      for {settle, after_ms} <- [{:quiet, 2_000}, {:expire, 90_000}] do
        cmd = present_cmd(:ordinary, 1, @t0)
        {:ok, inflight} = apply_cmd(%{"metadata" => %{}}, cmd, @t0)
        {:ok, observed} = tr!(inflight, "tr_observe", "held", @t0 + 1_000)

        assert {:error, :proactive_notification_budget_exhausted} =
                 tr!(observed, "tr_propose", "held", @t0 + 1_000)

        released =
          case settle do
            :quiet ->
              {:ok, quiet} =
                apply_cmd(
                  observed,
                  %{
                    "action" => "quiet",
                    "key" => cmd["key"],
                    "generation" => 1,
                    "request_id" => "q-held",
                    "reason" => "already resolved"
                  },
                  @t0 + after_ms
                )

              quiet

            :expire ->
              observed
          end

        assert {:ok, _} = tr!(released, "tr_propose", "held", @t0 + after_ms)
      end
    end

    test "T7: T/R writes leave Home's matters byte for byte, full by count or by bytes" do
      day = 86_400_000
      now = @t0 + 30 * day

      # 127 recent matters and one untouched for 20 days and not watched, which Home's eviction would take.
      by_count =
        for(i <- 1..127, do: home_entry("home-#{i}", now - 3_600_000 + i))
        |> Kernel.++([home_entry("old", now - 20 * day)])
        |> with_entries()

      # 118 matters 50 bytes below 256 KB.
      by_bytes = home_of_bytes(118, 255_950, now - 3_600_000)

      for {label, conv} <- [{"by count", by_count}, {"by bytes", by_bytes}] do
        before = mail_store(conv)

        # Observed past the per-owner cap, delivered as a card and as a claimed draft, accepted and linked,
        # dismissed and reopened.
        after_all =
          conv
          |> observe_all!(for(i <- 1..20, do: "life-#{i}"), now)
          |> tr!("tr_propose", "life-20", now + 100)
          |> ok!()
          |> tr!("tr_draft", "life-19", now + 101, %{"draft_id" => "d-life", "draft_rev" => 1})
          |> ok!()
          |> tr!("tr_claim", "life-19", now + 31 * 60_000, %{
            "draft_rev" => 1,
            "device_id" => "mac-a"
          })
          |> ok!()
          |> tr!("tr_accept", "life-18", now + 103, %{
            "lane" => "T",
            "target" => %{"kind" => "sandbox"}
          })
          |> ok!()
          |> tr!("tr_link_task", "life-18", now + 104, %{"task_id" => "task_life"})
          |> ok!()
          |> tr!("tr_dismiss", "life-17", now + 105)
          |> ok!()
          |> tr!("tr_observe", "life-17", now + 106, %{"reopen" => true})
          |> ok!()

        assert mail_store(after_all) == before, label
        assert byte_size(Jason.encode!(mail_store(after_all))) == byte_size(Jason.encode!(before))
        assert MailInteraction.entries(after_all) == MailInteraction.entries(conv), label
        assert map_size(MailInteraction.tr_entries(after_all)) == MailInteraction.tr_max_entries()
        assert tr_value(after_all, "life-20")["tr"]["delivered"] == epoch(after_all, "life-20")
        assert tr_value(after_all, "life-18")["task_id"] == "task_life"
      end
    end

    test "T7: one owner keeps at most tr_max_entries/0 proposals never shown, without a draft going first" do
      cap = MailInteraction.tr_max_entries()

      for observed <- [cap - 1, cap, cap + 1, 2 * cap + 7] do
        conv = observe_all!(%{"metadata" => %{}}, for(i <- 1..observed, do: "o#{i}"), @t0)
        entries = owner_tr_entries(conv)
        assert length(entries) == min(observed, cap)
        # The newest roots stay; the oldest observations went first.
        assert Enum.any?(entries, &(&1["thread_id"] == "o#{observed}"))
      end

      half = div(cap, 2)

      draft = fn conv, root, t ->
        ok!(tr!(conv, "tr_draft", root, t, %{"draft_id" => "draft-#{root}", "draft_rev" => 1}))
      end

      # The drafted ones are the oldest.
      conv =
        Enum.reduce(1..half, %{"metadata" => %{}}, fn i, conv ->
          conv |> tr!("tr_observe", "r#{i}", @t0 + i) |> ok!() |> draft.("r#{i}", @t0 + i)
        end)

      conv = observe_all!(conv, for(i <- 1..half, do: "p#{i}"), @t0 + 100)
      conv = observe_all!(conv, for(i <- 1..half, do: "x#{i}"), @t0 + 1_000)

      for i <- 1..half do
        assert tr_value(conv, "r#{i}")["tr"]["draft"], "r#{i}"
        assert tr_value(conv, "p#{i}") == nil, "p#{i}"
      end

      # Every one drafted: the oldest drafted goes first.
      conv = Enum.reduce(1..half, conv, fn i, conv -> draft.(conv, "x#{i}", @t0 + 2_000 + i) end)
      conv = observe_all!(conv, ["y1"], @t0 + 3_000)
      assert tr_value(conv, "r1") == nil
      for i <- 2..half, do: assert(tr_value(conv, "r#{i}"), "r#{i}")
      for i <- 1..half, do: assert(tr_value(conv, "x#{i}"), "x#{i}")
    end

    test "T7: delivered, accepted, dismissed and reopened proposals neither count nor go for new roots" do
      cap = MailInteraction.tr_max_entries()
      t = @t0

      # Delivered and left unanswered, one every 5 hours (the ordinary notification cap is 5 a day).
      conv =
        Enum.reduce(1..cap, %{"metadata" => %{}}, fn i, conv ->
          at = t + i * 5 * 3_600_000

          conv
          |> tr!("tr_observe", "d#{i}", at)
          |> ok!()
          |> tr!("tr_propose", "d#{i}", at)
          |> ok!()
        end)

      # Accepted, with a Task.
      conv =
        Enum.reduce(1..4, conv, fn i, conv ->
          at = t + (cap + 1) * 5 * 3_600_000 + i

          conv
          |> tr!("tr_observe", "a#{i}", at)
          |> ok!()
          |> tr!("tr_accept", "a#{i}", at, %{"lane" => "T", "target" => %{"kind" => "sandbox"}})
          |> ok!()
          |> tr!("tr_link_task", "a#{i}", at, %{"task_id" => "task_a#{i}"})
          |> ok!()
        end)

      # Dismissed once from the list; reopened once and dismissed again; reopened and open.
      at = t + (cap + 2) * 5 * 3_600_000

      conv =
        conv
        |> tr!("tr_observe", "list", at)
        |> ok!()
        |> tr!("tr_dismiss", "list", at + 1)
        |> ok!()
        |> tr!("tr_observe", "twice", at + 2)
        |> ok!()

      first = epoch(conv, "twice")

      conv =
        conv
        |> tr!("tr_dismiss", "twice", at + 3)
        |> ok!()
        |> tr!("tr_observe", "twice", at + 4, %{"reopen" => true})
        |> ok!()

      second = epoch(conv, "twice")
      assert "ep_" <> _ = second
      assert second != first

      conv =
        conv
        |> tr!("tr_dismiss", "twice", at + 5)
        |> ok!()
        |> tr!("tr_observe", "again", at + 6)
        |> ok!()
        |> tr!("tr_dismiss", "again", at + 7)
        |> ok!()
        |> tr!("tr_observe", "again", at + 8, %{"reopen" => true})
        |> ok!()

      kept = for(i <- 1..cap, do: "d#{i}") ++ for(i <- 1..4, do: "a#{i}") ++ ~w(list twice again)
      before = Map.new(kept, &{&1, tr_value(conv, &1)})
      later = observe_all!(conv, for(i <- 1..40, do: "n#{i}"), at + 1_000)

      for {root, value} <- before, do: assert(tr_value(later, root) == value, root)
      assert length(unseen_first_round(later)) == cap

      # Its one reopen used, the dismissed root does not reopen again.
      again = ok!(tr!(later, "tr_observe", "twice", at + 2_000, %{"reopen" => true}))
      assert epoch(again, "twice") == second
      assert tr_value(again, "twice")["state"] == "handled"
    end

    test "T7: proactive_tr keeps 64 proposals and 64 KB, evicting unshown, then settled, then stale ones" do
      day = 86_400_000
      now = @t0 + 30 * day
      template = template(now)
      fresh = &proposal(template, &1, &2, now - 3_600_000)

      # Only fresh proposals shown, reopened or accepted: none goes, and a new root is refused.
      held =
        (for(i <- 1..40, do: fresh.("s#{i}", :shown)) ++
           for(i <- 1..12, do: fresh.("r#{i}", :reopened)) ++
           for(i <- 1..12, do: fresh.("a#{i}", :accepted)))
        |> with_proposals()

      assert tr!(held, "tr_observe", "new", now) == {:error, :mail_tracking_capacity}

      # Settled ones go before them, oldest first; an unshown one goes before a settled one.
      settled =
        (for(i <- 1..60, do: fresh.("s#{i}", :shown)) ++
           for(i <- 1..4, do: proposal(template, "h#{i}", :handled, now - 2 * day + i)))
        |> with_proposals()

      one = ok!(tr!(settled, "tr_observe", "n1", now))

      assert MapSet.difference(tr_keys(settled), tr_keys(one)) ==
               MapSet.new([MailInteraction.tr_key("h1")])

      two = ok!(tr!(one, "tr_observe", "n2", now + 1))

      assert MapSet.difference(tr_keys(one), tr_keys(two)) ==
               MapSet.new([MailInteraction.tr_key("n1")])

      # An active proposal untouched for 14 days goes; one day less, it stays.
      for {age, evicted?} <- [{14 * day, true}, {14 * day - 1, false}] do
        conv =
          (for(i <- 1..63, do: fresh.("s#{i}", :shown)) ++
             [proposal(template, "stale", :stale, now - age)])
          |> with_proposals()

        if evicted? do
          assert tr_value(ok!(tr!(conv, "tr_observe", "n", now)), "stale") == nil
        else
          assert tr!(conv, "tr_observe", "n", now) == {:error, :mail_tracking_capacity}
        end
      end

      # By bytes: large proposals near 64 KB.
      big = %{"source_url" => "https://example.test/" <> String.duplicate("u", 1_980)}

      large = fn root, kind, at ->
        {key, value} = proposal(template, root, kind, at)
        {key, Map.merge(value, big)}
      end

      # Exactly `bytes` long, by the first proposal's subject.
      padded = fn [{key, value} | rest], bytes ->
        unpadded = tr_bytes(with_proposals([{key, Map.put(value, "subject", "")} | rest]))
        subject = String.duplicate("s", bytes - unpadded)
        conv = with_proposals([{key, Map.put(value, "subject", subject)} | rest])
        assert tr_bytes(conv) == bytes
        conv
      end

      many = for i <- 1..24, do: large.("b#{i}", :shown, now - 3_600_000 + i)

      assert tr!(padded.(many, 63_000), "tr_observe", "n", now, big) ==
               {:error, :mail_tracking_capacity}

      with_old = padded.(many ++ [large.("old", :handled, now - day)], 63_000)
      written = ok!(tr!(with_old, "tr_observe", "n", now, big))
      assert tr_value(written, "old") == nil and tr_value(written, "n")
      assert tr_bytes(written) <= 64_000
    end

    test "T7: linking a Task settles a proposal as handled, replayed too, and the store evicts it as settled" do
      now = @t0
      accept = %{"lane" => "T", "target" => %{"kind" => "sandbox"}}

      conv =
        %{"metadata" => %{}}
        |> tr!("tr_observe", "acc", now)
        |> ok!()
        |> tr!("tr_propose", "acc", now)
        |> ok!()
        |> tr!("tr_accept", "acc", now + 1, accept)
        |> ok!()
        |> tr!("tr_link_task", "acc", now + 2, %{"task_id" => "task_acc"})
        |> ok!()

      value = tr_value(conv, "acc")
      assert value["state"] == "handled" and value["task_id"] == "task_acc"
      refute Map.has_key?(value["tr"], "lane") or Map.has_key?(value["tr"], "draft")
      assert %{"accepted" => true, "dismissed" => false} = MailInteraction.tr_view(value)
      assert value["acceptance_receipt"]["lane"] == "T"
      assert value["tr"]["anchor"] == "acme/api/issues/acc"

      same = &Map.drop(&1, ~w(generation changed_at))
      replayed = conv |> tr!("tr_accept", "acc", now + 3, accept) |> ok!()

      replayed =
        replayed |> tr!("tr_link_task", "acc", now + 4, %{"task_id" => "task_acc"}) |> ok!()

      assert same.(tr_value(replayed, "acc")) == same.(value)

      assert tr!(replayed, "tr_link_task", "acc", now + 5, %{"task_id" => "task_other"}) ==
               {:error, :tr_already_accepted}

      # A proposal accepted and linked before linking settled it: linking the same Task again settles it.
      active =
        Map.put(value, "state", "active") |> Map.put("tr", Map.put(value["tr"], "lane", "T"))

      conv = with_proposals([{MailInteraction.tr_key("acc"), active}])
      settled = ok!(tr!(conv, "tr_link_task", "acc", now + 6, %{"task_id" => "task_acc"}))
      assert tr_value(settled, "acc")["state"] == "handled"
      refute Map.has_key?(tr_value(settled, "acc")["tr"], "lane")

      # With 63 fresh shown proposals, a new root takes the settled one's place.
      template = template(now)

      full =
        (for(i <- 1..63, do: proposal(template, "s#{i}", :shown, now + 10)) ++
           [{MailInteraction.tr_key("acc"), tr_value(settled, "acc")}])
        |> with_proposals()

      written = ok!(tr!(full, "tr_observe", "n", now + 20))
      assert tr_value(written, "acc") == nil
      assert map_size(MailInteraction.tr_entries(written)) == 64
    end

    test "T7: a pre-split proposal row holds none of Home's room, linked to a Task or not" do
      day = 86_400_000
      now = @t0 + 30 * day
      legacy = pre_split("legacy", now - 3_600_000, %{"task_id" => "cnv_task"})
      {legacy_key, _} = legacy

      conv =
        for(i <- 1..127, do: home_entry("home-#{i}", now - 3_600_000 + i))
        |> Kernel.++([legacy])
        |> with_entries()

      refute Map.has_key?(MailInteraction.entries(conv), legacy_key)
      assert {:ok, written} = apply_cmd(conv, home_present("incoming"), now)
      refute Map.has_key?(mail_store(written), legacy_key)

      assert MapSet.new(Map.keys(mail_store(written))) ==
               MapSet.new(Map.keys(MailInteraction.entries(conv)))
               |> MapSet.put(MailInteraction.key("internal", "incoming"))

      # Forty observations of the old layout: no Home matters, and the next Home write drops them.
      conv =
        (for(i <- 1..5, do: home_entry("home-#{i}", now - 3_600_000 + i)) ++
           for(i <- 1..40, do: pre_split("old-#{i}", now - 60_000 + i, %{})))
        |> with_entries()

      assert map_size(MailInteraction.entries(conv)) == 5
      assert {:ok, written} = apply_cmd(conv, home_present("next"), now)
      assert map_size(mail_store(written)) == 6
      assert mail_store(written) == MailInteraction.entries(written)

      # No new proposal row is written to Home's store.
      assert MailInteraction.plan(
               with_entries([]),
               @owner,
               home_present("x", %{
                 "key" => MailInteraction.tr_key("x"),
                 "account_id" => "proactive_root"
               }),
               now
             ) == {:error, :invalid_mail_source}
    end

    test "T7: a command a pre-split proposal row left pending finishes only by its exact replay" do
      now = @t0
      key = MailInteraction.tr_key("legacy")

      snooze = %{
        "action" => "snooze",
        "key" => key,
        "generation" => 3,
        "request_id" => "snooze-1",
        "run_at" => now + 3_600_000
      }

      # As Home reserved the snooze: the next generation, its Schedule and the command pending.
      {_, row} =
        legacy =
        pre_split("legacy", now - 60_000, %{
          "state" => "snoozed",
          "generation" => 4,
          "run_at" => now + 3_600_000,
          "schedule_id" => "sch_legacy",
          "tr" => %{"anchor" => "acme/api/issues/legacy", "delivered" => "e1", "reopens" => 0},
          "pending" => %{"command" => snooze, "old_schedule_id" => nil}
        })

      conv = with_entries([legacy, home_entry("home-1", now - 60_000)])
      refute Map.has_key?(MailInteraction.entries(conv), key)

      # The lane writes the same root apart, never held by Home's pending command.
      assert {:ok, observed} = tr!(conv, "tr_observe", "legacy", now)
      assert tr_value(observed, "legacy")["state"] == "active"
      assert mail_store(observed) == mail_store(conv)

      # Another command waits for it; its exact replay is let through.
      for other <- [
            %{snooze | "request_id" => "snooze-2"},
            %{snooze | "run_at" => now + 7_200_000},
            %{"action" => "handled", "key" => key, "generation" => 3, "request_id" => "h-1"}
          ] do
        assert MailInteraction.plan(conv, @owner, other, now) == {:error, :mail_operation_pending},
               inspect(other)
      end

      assert {:ok, %{"pending" => %{}}} = MailInteraction.plan(conv, @owner, snooze, now)

      # Once its effect ran (the actor's commit), it is no matter for any command, and the next Home write
      # drops it.
      finished = MailInteraction.commit(conv, key, Map.delete(row, "pending"), "t7", now)

      assert MailInteraction.plan(finished, @owner, snooze, now) ==
               {:error, :mail_source_not_found}

      assert {:ok, written} = apply_cmd(finished, home_present("next"), now)
      refute Map.has_key?(mail_store(written), key)
    end

    test "T7: a root observed again after its proposal went has a new intent epoch; an accept naming the old one is refused" do
      accept = %{"lane" => "T", "target" => %{"kind" => "sandbox"}}

      conv = ok!(tr!(%{"metadata" => %{}}, "tr_observe", "acc", @t0))
      old = epoch(conv, "acc")

      accepted =
        conv
        |> tr!("tr_propose", "acc", @t0)
        |> ok!()
        |> tr!("tr_accept", "acc", @t0 + 1, accept)
        |> ok!()
        |> tr!("tr_link_task", "acc", @t0 + 2, %{"task_id" => "task-1"})
        |> ok!()

      gone = tr_forget(accepted, "acc")

      assert tr!(gone, "tr_accept", "acc", @t0 + 3, Map.put(accept, "intent_epoch", old)) ==
               {:error, :mail_source_not_found}

      again = ok!(tr!(gone, "tr_observe", "acc", @t0 + 4))
      assert epoch(again, "acc") != old
      assert "ep_" <> _ = old

      assert tr!(again, "tr_accept", "acc", @t0 + 5, Map.put(accept, "intent_epoch", old)) ==
               {:error, :mail_source_changed}
    end

    test "T7: a late link of an evicted epoch never lands on the next one; the next one links its own Task" do
      accept = %{"lane" => "T", "target" => %{"kind" => "sandbox"}}

      a =
        %{"metadata" => %{}}
        |> tr!("tr_observe", "acc", @t0)
        |> ok!()
        |> tr!("tr_accept", "acc", @t0 + 1, accept)
        |> ok!()
        |> tr!("tr_link_task", "acc", @t0 + 2, %{"task_id" => "task-A"})
        |> ok!()

      old = tr_value(a, "acc")["acceptance_receipt"]

      # Gone, observed again and accepted at the next epoch, its Task not linked yet.
      b =
        a
        |> tr_forget("acc")
        |> tr!("tr_observe", "acc", @t0 + 3)
        |> ok!()
        |> tr!("tr_accept", "acc", @t0 + 4, accept)
        |> ok!()

      receipt = tr_value(b, "acc")["acceptance_receipt"]
      assert receipt["intent_epoch"] != old["intent_epoch"]

      for {label, link} <- [
            {"old receipt", Map.take(old, ~w(intent_epoch delegate_request_id))},
            {"old request id", %{"delegate_request_id" => old["delegate_request_id"]}},
            {"old epoch", %{"intent_epoch" => old["intent_epoch"]}}
          ] do
        assert tr!(b, "tr_link_task", "acc", @t0 + 5, Map.put(link, "task_id", "task-A")) ==
                 {:error, :mail_source_changed},
               label
      end

      for missing <- ~w(intent_epoch delegate_request_id task_id) do
        assert tr!(b, "tr_link_task", "acc", @t0 + 5, %{"task_id" => "task-B", missing => nil}) ==
                 {:error, :invalid_mail_action},
               missing
      end

      linked = ok!(tr!(b, "tr_link_task", "acc", @t0 + 6, %{"task_id" => "task-B"}))
      assert %{"state" => "handled", "task_id" => "task-B"} = tr_value(linked, "acc")
      assert tr_value(linked, "acc")["acceptance_receipt"] == receipt
    end

    test "T7: a proposal that becomes unshown again keeps the owner at tr_max_entries/0" do
      cap = MailInteraction.tr_max_entries()

      # One draft claimed on a device (shown, so not counted), then 16 observations.
      claimed =
        %{"metadata" => %{}}
        |> tr!("tr_observe", "x", @t0)
        |> ok!()
        |> tr!("tr_draft", "x", @t0, %{"draft_id" => "d-x", "draft_rev" => 1})
        |> ok!()
        |> tr!("tr_claim", "x", @t0, %{"draft_rev" => 1, "device_id" => "mac-a"})
        |> ok!()
        |> observe_all!(for(i <- 1..cap, do: "o#{i}"), @t0 + 1_000)

      assert length(unseen_first_round(claimed)) == cap

      for {label, action, extra} <- [
            {"withdrawn", "tr_withdraw", %{"draft_id" => "d-x"}},
            {"draft gone, reopened", "tr_observe", %{"draft_gone" => true, "reopen" => true}}
          ] do
        conv = ok!(tr!(claimed, action, "x", @t0 + 2_000, extra))
        assert MailInteraction.tr_unseen_first_round?(tr_value(conv, "x")), label
        assert length(unseen_first_round(conv)) == cap, label
        # The one observed least lately went.
        assert tr_value(conv, "o1") == nil, label
      end
    end

    test "T7: a settled proposal keeps only its anchor and mutual ticket edge keys, however often it reopens" do
      edges = [
        %{"k" => "acme/api/issues/7", "t" => "github", "m" => true},
        %{"k" => "notion.so/" <> String.duplicate("p", 180), "t" => "notion", "m" => false},
        %{"k" => "acme/api/pull/9", "t" => "github", "m" => false},
        %{"k" => "linear.app/acme/ISS-1", "t" => "linear", "m" => true}
      ]

      assert {:error, :invalid_mail_action} =
               tr!(%{"metadata" => %{}}, "tr_observe", "long", @t0, %{
                 "anchor" => String.duplicate("a", 257)
               })

      conv = ok!(tr!(%{"metadata" => %{}}, "tr_observe", "settle", @t0, %{"edges" => edges}))

      settled_ok = fn conv ->
        settled = tr_value(conv, "settle")
        assert settled["state"] == "handled"

        assert settled["tr"]["edges"] == [
                 %{"k" => "acme/api/issues/7", "m" => true},
                 %{"k" => "linear.app/acme/ISS-1", "m" => true}
               ]

        refute Map.has_key?(settled["tr"], "delivered_device")
        assert byte_size(Jason.encode!(settled)) < 2_048
      end

      # Delivered and dismissed, reopened once with its edges back, delivered and dismissed at the new epoch,
      # then observed again with new edges (no further reopen): settled each time, it stays small.
      conv = conv |> tr!("tr_propose", "settle", @t0 + 1) |> ok!()
      conv = conv |> tr!("tr_dismiss", "settle", @t0 + 2) |> ok!()
      settled_ok.(conv)
      first = epoch(conv, "settle")

      conv =
        ok!(tr!(conv, "tr_observe", "settle", @t0 + 3, %{"reopen" => true, "edges" => edges}))

      assert epoch(conv, "settle") != first and
               length(tr_value(conv, "settle")["tr"]["edges"]) == 4

      t = @t0 + 31 * 60_000
      conv = conv |> tr!("tr_propose", "settle", t) |> ok!()
      conv = conv |> tr!("tr_dismiss", "settle", t + 1) |> ok!()
      settled_ok.(conv)

      conv =
        ok!(tr!(conv, "tr_observe", "settle", t + 2, %{"reopen" => true, "edges" => edges}))

      settled_ok.(conv)
    end

    test "T7: a delivery carrying a deadline is refused from that instant on, unchanged and uncharged" do
      budget = &MailInteraction.budget_status(&1, @owner, @t0, fn b -> b end)
      observed = ok!(tr!(%{"metadata" => %{}}, "tr_observe", "late", @t0))

      drafted =
        ok!(tr!(observed, "tr_draft", "late", @t0, %{"draft_id" => "d-late", "draft_rev" => 1}))

      for {action, conv, extra} <- [
            {"tr_propose", observed, %{}},
            {"tr_claim", drafted, %{"draft_rev" => 1, "device_id" => "mac-a"}}
          ] do
        assert tr!(conv, action, "late", @t0, Map.put(extra, "deliver_before_ms", @t0)) ==
                 {:error, :tr_delivery_expired},
               action

        assert {:ok, delivered} =
                 tr!(conv, action, "late", @t0, Map.put(extra, "deliver_before_ms", @t0 + 1))

        assert tr_value(delivered, "late")["tr"]["delivered"] == epoch(delivered, "late"), action
        refute tr_value(conv, "late")["tr"]["delivered"], action
        assert budget.(delivered) != budget.(conv), action

        # Spent once: the same delivery again is refused and spends nothing.
        assert tr!(delivered, action, "late", @t0, extra) == {:error, :tr_already_delivered},
               action

        # Past the 30-minute spacing, one notification of the day is gone.
        left = fn conv ->
          {:open, left} =
            MailInteraction.pool_budget(conv, @owner, :ordinary, :notification, @t0 + 31 * 60_000)

          left
        end

        assert left.(conv) - left.(delivered) == 1, action
      end
    end
  end
end
