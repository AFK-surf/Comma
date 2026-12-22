defmodule Salix.Bindings.MeetingPersonalPublication do
  @moduledoc "One bounded personal-notice batch through the Conversation log."

  alias Salix.Bindings.MeetingPublicationReceiver
  alias SalixMeet.{MeetingPlan, PersonalPreparation}
  alias SalixMeet.Ports.PersonalPreparation, as: Provider

  @retry_delay_ms 30_000

  def receive(payload, opts) do
    group_id = payload["group_id"]
    plan_id = payload["meeting_plan_id"]
    opts = Keyword.put(opts, :kind, "personal")

    with {:ok, _due} <- MeetingPlan.card_action(group_id, plan_id, opts),
         {:ok, plan} <- MeetingPlan.get(group_id, plan_id),
         :ok <- MeetingPlan.validate_report(plan),
         discovery = PersonalPreparation.prepare_reminders(plan),
         {:ok, pending} <- PersonalPreparation.pending(plan, opts),
         {:ok, recipients} <- current_recipients(plan, pending, opts),
         :ok <- publish_batch(plan, pending, recipients, opts),
         {:ok, more_attendees} <- discovery,
         {:ok, remains} <- PersonalPreparation.has_pending?(plan) do
      if remains or more_attendees do
        {:ok, :continue}
      else
        with :ok <- MeetingPlan.checkpoint_card_sent(group_id, plan_id, kind: "personal"),
             do: {:ok, :fired}
      end
    else
      {:settle, _} ->
        expire(group_id, plan_id)

      {:error, :stale_dispatch_revision} ->
        supersede(group_id, plan_id, opts)

      {:error, reason}
      when reason in [
             :meeting_plan_inactive,
             :calendar_event_cancelled,
             :calendar_event_changed,
             :calendar_event_not_found
           ] ->
        settle(group_id, plan_id, reason, opts)

      {:error, _} = error ->
        error
    end
  end

  # The event changed since the last calendar scan. Planning it again now
  # mints the new revision's personal notice; this revision's notice is then
  # superseded, not lost. A plan that does not get a new revision settles. A
  # failed reconcile may have rotated the revision already, so it retries
  # rather than settling the new revision's notice.
  defp supersede(group_id, plan_id, opts) do
    with {:ok, old} <- MeetingPlan.get(group_id, plan_id),
         {:ok, current} <- MeetingPlan.reconcile_occurrence(group_id, old["occurrence_ref"]) do
      revision = is_map(current) && get_in(current, ["preparation", "dispatch_revision"])

      if is_binary(revision) and current["status"] == "planned" and
           revision != get_in(old, ["preparation", "dispatch_revision"]) do
        with :ok <- PersonalPreparation.expire(old) do
          MeetingPlan.report_settled(group_id, plan_id, "personal", :superseded)
          {:ok, :fired}
        end
      else
        settle(group_id, plan_id, :stale_dispatch_revision, opts)
      end
    end
  end

  defp settle(group_id, plan_id, reason, opts) do
    case MeetingPlan.settle_card(group_id, plan_id, reason, opts) do
      {:settle, _} -> expire(group_id, plan_id)
      error -> error
    end
  end

  defp expire(group_id, plan_id) do
    with {:ok, plan} <- MeetingPlan.get(group_id, plan_id),
         :ok <- PersonalPreparation.expire(plan),
         do: {:ok, :fired}
  end

  defp current_recipients(_plan, [], _opts), do: {:ok, []}

  defp current_recipients(plan, pending, opts) do
    case Provider.current_recipients(plan, pending) do
      {:error, reason} = error ->
        # Delay this page, so the next invocation can serve later recipients.
        Enum.reduce_while(pending, error, fn recipient, original ->
          case defer(plan, recipient, reason, opts) do
            :ok -> {:cont, original}
            {:error, _} = failed -> {:halt, failed}
          end
        end)

      result ->
        result
    end
  end

  defp defer(plan, recipient, reason, opts) do
    retry_at = Keyword.get(opts, :now, SystemsClock.system_time(:millisecond)) + @retry_delay_ms
    PersonalPreparation.defer(plan, recipient["user_id"], retry_at, reason)
  end

  defp publish_batch(plan, pending, recipients, opts) do
    Enum.reduce(pending, :ok, fn recipient, result ->
      outcome =
        if Enum.any?(
             recipients,
             &(Map.take(&1, ~w(user_id email)) == Map.take(recipient, ~w(user_id email)))
           ) do
          publish_one(plan, recipient, opts)
        else
          PersonalPreparation.settle(plan, recipient["user_id"], "skipped")
        end

      outcome =
        case outcome do
          {:error, reason} = error ->
            case defer(plan, recipient, reason, opts) do
              :ok -> error
              failed -> failed
            end

          :ok ->
            :ok
        end

      case {result, outcome} do
        {:ok, :ok} -> :ok
        {{:error, _}, _} -> result
        {_, {:error, _} = error} -> error
      end
    end)
  end

  defp publish_one(plan, recipient, opts) do
    group_id = plan["group_id"]
    plan_id = plan["meeting_plan_id"]
    connect_id = get_in(plan, ["publication_target", "params", "connect_id"])
    provider = get_in(plan, ["publication_target", "provider"])
    user_id = recipient["user_id"]

    with {:ok, true} <- PersonalPreparation.enabled?(group_id, connect_id, user_id),
         advice = authorized_advice(plan, recipient),
         true <- advice != "" or not channel_notice_configured?(plan),
         {:ok, channel} <- Provider.open_dm(plan, recipient),
         :ok <- MeetingPlan.validate_report(plan),
         {:ok, action} <- MeetingPlan.card_action(group_id, plan_id, opts),
         {:ok, :queued} <-
           MeetingPublicationReceiver.queue_notice(group_id, plan_id, %{
             "provider" => provider,
             "params" => direct_params(provider, connect_id, channel),
             "text" => action["text"] <> advice <> destination_hint(plan, provider),
             "not_after_ms" => action["not_after_ms"],
             "idempotency_key" => "calendar-personal:" <> plan_id <> ":" <> user_id
           }) do
      PersonalPreparation.settle(plan, user_id, "queued")
    else
      {:ok, false} ->
        PersonalPreparation.settle(plan, user_id, "skipped")

      # The team notice already carries the title, time and links.
      false ->
        PersonalPreparation.settle(plan, user_id, "skipped")

      {:settle, _} ->
        PersonalPreparation.settle(plan, user_id, "skipped")

      {:error, _} = error ->
        error
    end
  end

  defp channel_notice_configured?(plan) do
    plan["channel_notice"] != false and
      get_in(plan, ["publication_target", "tool"]) not in [nil, "", "none"]
  end

  # Without a team notice, the first personal reminder says once that
  # notices can go to the Group's other platform
  # (`SalixMeet.CalendarConfiguration.destination_hint/2`).
  defp destination_hint(plan, provider) do
    with true <- plan["managed_calendar"] == true,
         "none" <- get_in(plan, ["publication_target", "tool"]),
         hint when hint != "" <-
           SalixMeet.CalendarConfiguration.destination_hint(plan["group_id"], provider) do
      "\n\n" <> hint
    else
      _ -> ""
    end
  end

  # A Slack notice goes to the DM channel opened for the person; a
  # Feishu/Lark notice to the person's private chat with the bot, by open_id.
  defp direct_params(provider, connect_id, open_id) when provider in ["feishu", "lark"],
    do: %{"connect_id" => connect_id, "user_id" => open_id}

  defp direct_params(_provider, connect_id, channel),
    do: %{"connect_id" => connect_id, "channel" => channel}

  defp authorized_advice(plan, %{"report" => %{"text" => text} = report} = recipient)
       when is_binary(text) and text != "" do
    with :ok <- Provider.authorize_report(plan, recipient, report["sources_label"]),
         :ok <-
           SalixMeet.PreparationSources.authorize_files(plan, Map.get(report, "source_files", [])) do
      "\n\n" <> text
    else
      # Withhold advice whose sources cannot be verified. Without a team
      # notice, a current attendee still gets the title, time and entry links.
      {:error, _} -> ""
    end
  end

  defp authorized_advice(_plan, _recipient), do: ""
end
