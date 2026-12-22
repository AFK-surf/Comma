defmodule CommaWeb.ProactiveTrIsolationContractTest do
  @moduledoc """
  Desktop T/R proposals live in the Home conversation's `proactive_tr`
  (`SalixIM.MailInteraction.tr_entries/1`), apart from Home's own matters
  (`mail_interactions`, `SalixIM.MailInteraction.entries/1`).

  T6: no Home reader sees a T/R proposal, in any state (observed, delivered,
  claimed, accepted, dismissed or reopened), and a T/R write leaves Home's
  matters as they were:
    * `CommaWeb.ProactiveCheck.matters/3`, `CommaWeb.HomeMail.sources/2` (the
      Router's `"sources"`) and the notebook's matters
      (`CommaWeb.ProactiveNotebook.matters/2`) leave it out and keep every real
      reminder;
    * Home's own commands (`SalixIM.MailInteraction.plan/5`) find no proposal;
    * a Router reference without a key (`CommaWeb.Proactive.unnamed_matter/2`)
      never names one;
    * `CommaWeb.MemberPortrait.feedback_signals/5` never reads a T/R proposal
      (`proactive_root`) as feedback on the Router, settled or not.

  T7: T/R delivery admission (`CommaWeb.ProactiveTr.awake/2`) is Home's night
  quiet (`CommaWeb.ProactiveCheck.quiet_hours_until_ms/4`, ordinary pool) at
  every local hour, and a timezone that is not local (`nil`, empty, `UTC` and its
  aliases) is never quiet. A quiet proposal is neither delivered nor charged
  (the path from admission to the Home conversation:
  `CommaWeb.ProactiveTrTest`).
  """

  use SystemsClock.Case, async: true

  alias CommaWeb.{
    HomeMail,
    MemberPortrait,
    Proactive,
    ProactiveCheck,
    ProactiveNotebook,
    ProactiveTr
  }

  alias SalixIM.MailInteraction

  @owner "u_t6_owner"
  # 2026-12-10 12:00 UTC.
  @now_ms 1_796_904_000_000

  defp tr!(conv, action, root, now, extra \\ %{}) do
    command =
      Map.merge(
        %{
          "action" => action,
          "key" => MailInteraction.tr_key(root),
          "root_key" => root,
          "anchor" => "acme/api/issues/#{root}",
          "title" => "Discussion #{root}",
          "source_url" => "https://github.com/acme/api/issues/#{root}",
          "request_id" => "tr-#{action}-#{root}",
          "evidence_rev" => "ev1:#{root}",
          "intent_epoch" =>
            (MailInteraction.tr_entries(conv)[MailInteraction.tr_key(root)] || %{})["message_id"]
        },
        extra
      )

    %{} = MailInteraction.tr_apply(conv, @owner, command, now, "t6")
  end

  # `observations` roots only observed, and one proposal in each other state: delivered as a card,
  # delivered as a claimed draft, accepted with a Task, dismissed, and reopened.
  defp all_states!(conv, observations) do
    conv =
      Enum.reduce(1..observations//1, conv, fn i, conv ->
        tr!(conv, "tr_observe", "o#{i}", @now_ms - 60_000 + i)
      end)

    conv
    |> tr!("tr_observe", "shown", @now_ms - 100)
    |> tr!("tr_propose", "shown", @now_ms - 100)
    |> tr!("tr_observe", "claimed", @now_ms - 90)
    |> tr!("tr_draft", "claimed", @now_ms - 90, %{"draft_id" => "d-claimed", "draft_rev" => 1})
    |> tr!("tr_claim", "claimed", @now_ms + 31 * 60_000, %{
      "draft_id" => "d-claimed",
      "draft_rev" => 1,
      "device_id" => "mac-a"
    })
    |> tr!("tr_observe", "accepted", @now_ms - 80)
    |> tr!("tr_accept", "accepted", @now_ms - 80, %{
      "lane" => "T",
      "target" => %{"kind" => "sandbox"}
    })
    |> then(fn conv ->
      receipt =
        MailInteraction.tr_entries(conv)[MailInteraction.tr_key("accepted")]["acceptance_receipt"]

      tr!(conv, "tr_link_task", "accepted", @now_ms - 80, %{
        "task_id" => "task_accepted",
        "delegate_request_id" => receipt["delegate_request_id"]
      })
    end)
    |> tr!("tr_observe", "dismissed", @now_ms - 70)
    |> tr!("tr_dismiss", "dismissed", @now_ms - 70)
    |> tr!("tr_observe", "reopened", @now_ms - 60)
    |> tr!("tr_dismiss", "reopened", @now_ms - 60)
    |> tr!("tr_observe", "reopened", @now_ms - 50, %{"reopen" => true})
  end

  defp reminder!(conv, i, now) do
    key = MailInteraction.key("task", "home-#{i}")

    command = %{
      "action" => "present",
      "automatic" => true,
      "urgency" => "normal",
      "pool" => "agent",
      "assessment" => %{"role" => "act", "cost" => "task stopped"},
      "key" => key,
      "request_id" => "home-#{i}",
      "account_id" => "task",
      "thread_id" => "home-#{i}",
      "message_id" => "m1",
      "text" => "Reminder #{i}"
    }

    %{} = reserved = MailInteraction.reserve(conv, @owner, command, now, "t6")
    entry = MailInteraction.entries(reserved)[key]
    MailInteraction.commit(reserved, key, Map.delete(entry, "pending"), "t6")
  end

  describe "T6: Home readers never see a T/R proposal" do
    test "every Home reader leaves proposals out, in every state, and keeps every real reminder" do
      for reminders <- [1, 8, 19], observations <- [0, 12, 31] do
        conv =
          Enum.reduce(1..reminders, %{"metadata" => %{}}, fn i, conv ->
            reminder!(conv, i, @now_ms - 3_600_000 + i)
          end)

        before = get_in(conv, ["metadata", "mail_interactions"])
        conv = all_states!(conv, observations)
        real = for i <- 1..reminders, do: MailInteraction.key("task", "home-#{i}")
        proposals = conv |> MailInteraction.tr_entries() |> Map.keys() |> MapSet.new()
        label = "#{reminders} reminders, #{observations} observations"

        assert MapSet.size(proposals) > 0, label
        assert get_in(conv, ["metadata", "mail_interactions"]) == before, label
        assert conv |> MailInteraction.entries() |> Map.keys() |> MapSet.new() == MapSet.new(real)

        at = DateTime.from_unix!(@now_ms, :millisecond)
        matter_keys = conv |> ProactiveCheck.matters(@owner, at) |> MapSet.new(& &1["key"])
        source_keys = conv |> HomeMail.sources(@owner) |> MapSet.new(& &1["key"])

        notebook =
          conv
          |> ProactiveNotebook.matters(@owner)
          |> MapSet.new(&MailInteraction.key(&1["account_id"], &1["thread_id"]))

        for {reader, keys} <- [matters: matter_keys, sources: source_keys, notebook: notebook] do
          assert MapSet.disjoint?(keys, proposals), "#{reader}: #{label}"
          assert MapSet.subset?(MapSet.new(real), keys), "#{reader}: #{label}"
        end

        # Home's own commands find no proposal.
        for key <- proposals do
          assert MailInteraction.plan(
                   conv,
                   @owner,
                   %{
                     "action" => "handled",
                     "key" => key,
                     "generation" => MailInteraction.tr_entries(conv)[key]["generation"],
                     "request_id" => "router-handled"
                   },
                   @now_ms
                 ) == {:error, :mail_source_not_found},
                 label
        end
      end
    end

    test "a Router reference without a key never names a T/R proposal" do
      shown = all_states!(%{"metadata" => %{}}, 3)
      assert Proactive.unnamed_matter(shown, @owner) == {:error, :mail_source_not_found}

      both = reminder!(shown, 1, @now_ms + 1)

      assert Proactive.unnamed_matter(both, @owner) ==
               {:ok, MailInteraction.key("task", "home-1")}
    end

    test "feedback_signals never reads a T/R proposal as feedback on the Router" do
      for {state, count} <- [{"quiet", 2}, {"quiet", 6}, {"active", 3}, {"active", 6}] do
        entries = fn account ->
          Map.new(1..count, fn i ->
            {"#{account}:#{i}",
             %{
               "account_id" => account,
               "thread_id" => "#{i}",
               "owner_id" => @owner,
               "automatic" => true,
               "state" => state,
               "home_message_id" => "msg-#{account}-#{i}",
               "decision" => %{"decision" => "notify"},
               "subject" => "Release checklist #{i}",
               "source_url" => "https://github.com/acme/api/issues/#{i}",
               "changed_at" => @now_ms - 72 * 3_600_000
             }}
          end)
        end

        # The same matters from a real source are feedback, so the shape can make a signal.
        assert MemberPortrait.feedback_signals(nil, [], entries.("github"), [], @now_ms) != [],
               "#{state} x#{count}"

        assert MemberPortrait.feedback_signals(nil, [], entries.("proactive_root"), [], @now_ms) ==
                 [],
               "#{state} x#{count}"
      end
    end
  end

  describe "T7: T/R delivery keeps Home's night quiet" do
    test "admission is quiet_hours_until_ms/4 at every local hour, and a non-local timezone is never quiet" do
      day_start = DateTime.to_unix(~U[2026-12-10 00:00:00Z], :millisecond)

      for timezone <- [
            "Asia/Tokyo",
            "America/Los_Angeles",
            "Europe/Berlin",
            nil,
            "",
            "UTC",
            "Etc/UTC",
            "GMT"
          ],
          hour <- 0..23,
          minute <- [0, 59] do
        now_ms = day_start + (hour * 60 + minute) * 60_000
        scope = %{profile: %{timezone: timezone}}
        ports = %{clock: %{now: fn -> now_ms end}}

        expected =
          if is_nil(ProactiveCheck.quiet_hours_until_ms(timezone, %{}, "ordinary", now_ms)),
            do: {:ok, ProactiveCheck.quiet_hours_from_ms(timezone, now_ms)},
            else: {:skip, :quiet_hours}

        assert ProactiveTr.awake(scope, ports) == expected,
               "#{inspect(timezone)} #{hour}:#{minute}"

        local_hour =
          with tz when is_binary(tz) and tz not in ["", "UTC", "Etc/UTC", "GMT"] <- timezone,
               {:ok, local} <-
                 now_ms |> DateTime.from_unix!(:millisecond) |> DateTime.shift_zone(tz) do
            local.hour
          else
            _ -> nil
          end

        # Quiet exactly from 22:00 to 09:00 local, never without a local timezone.
        assert expected == {:skip, :quiet_hours} ==
                 (is_integer(local_hour) and (local_hour >= 22 or local_hour < 9)),
               "#{inspect(timezone)} #{hour}:#{minute}"
      end
    end

    test "quiet_hours_from_ms/2 is where quiet_hours_until_ms/4 starts, DST days included" do
      # Ordinary days and the DST switch days of 2026 in Los Angeles and Berlin.
      days = [~D[2026-12-10], ~D[2026-03-08], ~D[2026-03-29], ~D[2026-10-25], ~D[2026-11-01]]

      for timezone <- [
            "Asia/Tokyo",
            "America/Los_Angeles",
            "Europe/Berlin",
            "Etc/GMT",
            "UTC",
            nil
          ],
          day <- days,
          hour <- 0..23 do
        now_ms = DateTime.to_unix(DateTime.new!(day, Time.new!(hour, 30, 0)), :millisecond)
        until = &ProactiveCheck.quiet_hours_until_ms(timezone, %{}, "ordinary", &1)
        from = ProactiveCheck.quiet_hours_from_ms(timezone, now_ms)
        label = "#{inspect(timezone)} #{day} #{hour}:30Z"

        cond do
          is_nil(from) ->
            # Not a local timezone: never quiet.
            assert timezone in ["Etc/GMT", "UTC", nil], label
            assert until.(now_ms) == nil, label

          from == now_ms ->
            assert is_integer(until.(now_ms)), label

          true ->
            assert from > now_ms, label
            assert until.(from - 1) == nil, label
            assert is_integer(until.(from)), label

            local = from |> DateTime.from_unix!(:millisecond) |> DateTime.shift_zone!(timezone)
            assert {local.hour, local.minute, local.second} == {22, 0, 0}, label
        end
      end
    end
  end
end
