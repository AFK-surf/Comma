defmodule CommaWeb.ProactiveAttentionSource do
  @moduledoc """
  Projects provider-specific evidence and capabilities for proactive screening.
  It reads existing source items and leaves their stored and model-facing shapes intact.
  """

  alias Comma.Data.MemberSourceItem

  @capabilities %{
    "gmail" => [:full_mail, :receipt_time, :promotion_rescue],
    "outlook" => [:full_mail, :receipt_time, :calendar_events],
    "googlecalendar" => [:calendar_events]
  }

  defp supports?(toolkit, capability), do: capability in Map.get(@capabilities, toolkit, [])

  def full_mail?(toolkit), do: supports?(toolkit, :full_mail)

  def promotion_rescue?(item) do
    supports?(item["toolkit"], :promotion_rescue) and item["relationship"] == "mentions_your_work"
  end

  def calendar_event(%MemberSourceItem{toolkit: toolkit, facts: facts, context: context}) do
    if is_map(facts) and supports?(toolkit, :calendar_events) and
         Map.has_key?(facts, "start") and Map.has_key?(facts, "end") do
      context = if is_map(context), do: Map.take(context, ~w(status)), else: %{}
      Map.merge(context, facts)
    end
  end

  def calendar_event(_item), do: nil

  @doc "Whether a matter map represents a confirmed (non-invite) calendar event."
  def confirmed_calendar_matter?(%{"toolkit" => toolkit} = matter) do
    facts = matter["facts"] || %{}

    matter["relationship"] != "invited_you" and
      supports?(toolkit, :calendar_events) and
      (toolkit == "googlecalendar" or
         (is_map(facts) and Map.has_key?(facts, "start") and Map.has_key?(facts, "end")))
  end

  def confirmed_calendar_matter?(_matter), do: false

  @doc "Whether a confirmed (non-prep) calendar event matter has already started at `now`."
  def started_calendar_event?(matter, %DateTime{} = now),
    do: started_calendar_event?(matter, DateTime.to_unix(now, :millisecond))

  def started_calendar_event?(matter, now_ms) when is_map(matter) and is_integer(now_ms) do
    not (matter["meeting_prep"] == true) and confirmed_calendar_matter?(matter) and
      case SalixStore.ProactiveKernel.calendar_start_ms(matter["facts"] || %{}) do
        {:ok, start_ms} -> now_ms >= start_ms
        _ -> false
      end
  end

  @calendar_reminder_senders MapSet.new(["calendar-notification@google.com"])
  @calendar_reminder_subject_re ~r/\A\s*(?:notification|reminder|通知|提醒)\s*[:：]/iu

  def started_calendar_event?(_matter, _now), do: false

  @doc """
  Whether a mail matter is an automated routine start-time reminder email
  (for example, Google Calendar's `Notification: <event> @ <time>` mail)
  rather than an invitation, reschedule, or cancellation.
  """
  def routine_calendar_reminder_mail?(%{"toolkit" => toolkit} = matter)
      when toolkit in ~w(gmail outlook) do
    title = matter["title"] || get_in(matter, ["facts", "subject"]) || ""

    is_binary(title) and
      Regex.match?(@calendar_reminder_subject_re, title) and
      calendar_reminder_sender?(mail_sender(matter))
  end

  def routine_calendar_reminder_mail?(_matter), do: false

  defp mail_sender(matter) do
    case get_in(matter, ["facts", "sender"]) do
      sender when is_binary(sender) and sender != "" ->
        sender

      _ ->
        context_text = get_in(matter, ["context", "text"])

        if is_binary(context_text) do
          case Regex.run(~r/\A\s*(?:sender|from)\s*:\s*([^\r\n]+)/iu, context_text) do
            [_, sender] -> String.trim(sender)
            _ -> nil
          end
        end
    end
  end

  defp calendar_reminder_sender?(sender) when is_binary(sender) do
    address =
      case Regex.run(~r/<([^<>\s]+@[^<>\s]+)>/u, sender) do
        [_, addr] -> addr
        _ -> String.trim(sender)
      end
      |> String.downcase()

    MapSet.member?(@calendar_reminder_senders, address)
  end

  defp calendar_reminder_sender?(_sender), do: false

  def age_from(item) do
    if supports?(item["toolkit"], :receipt_time), do: receipt_time(item), else: item["arrivedAt"]
  end

  defp receipt_time(item) do
    with timestamp when is_binary(timestamp) <- get_in(item, ["facts", "messageTimestamp"]),
         {:ok, at, _offset} <- DateTime.from_iso8601(timestamp) do
      at
    else
      _ -> nil
    end
  end

  def member_account({"slack", %{} = subject}) do
    user_id = blank_to_nil(subject["provider_user_id"])
    team_id = blank_to_nil(subject["provider_workspace_id"])

    cached_name =
      case CommaWeb.SlackLocalMirror.cached_user_name(team_id, user_id) do
        {:ok, name} -> blank_to_nil(name)
        _ -> nil
      end

    entry =
      %{"toolkit" => "slack", "userId" => user_id, "name" => cached_name}
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    if Map.has_key?(entry, "userId"), do: [entry], else: []
  end

  def member_account({"github", %{} = subject}) do
    case blank_to_nil(subject["provider_login"]) do
      nil -> []
      login -> [%{"toolkit" => "github", "login" => login}]
    end
  end

  def member_account({"gmail", %{} = subject}) do
    case blank_to_nil(subject["provider_mailbox"]) do
      nil -> []
      mailbox -> [%{"toolkit" => "gmail", "mailbox" => mailbox}]
    end
  end

  def member_account({toolkit, %{} = subject}) when toolkit in ~w(outlook lark feishu) do
    entry =
      %{
        "toolkit" => toolkit,
        "mailbox" => blank_to_nil(subject["provider_mailbox"]),
        "userId" => blank_to_nil(subject["provider_user_id"])
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    if map_size(entry) > 1, do: [entry], else: []
  end

  def member_account(_other), do: []

  defp recipient_id(item, member_identity),
    do: blank_to_nil(item["recipient"]) || member_slack_user_id(member_identity)

  defp matter_entries(item) do
    [item] ++
      Enum.filter(List.wrap(item["members"]), &is_map/1) ++
      Enum.filter(List.wrap(item["related"]), &is_map/1)
  end

  defp slack_mentions(item) when is_map(item) do
    raw =
      [item["title"], item["excerpt"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n")

    {Comma.ProviderDisplay.slack_user_mentions(raw), Comma.ProviderDisplay.slack_broadcast?(raw)}
  end

  def mentioned_other_users(%{"toolkit" => "slack"} = item, facts, member_identity) do
    recipient = recipient_id(item, member_identity)
    user_names = if is_map(facts["userNames"]), do: facts["userNames"], else: %{}
    bots = bot_user_ids(item, facts)
    {mentions, _broadcast?} = slack_mentions(item)

    mentions
    |> Enum.reject(fn {id, _label} ->
      (is_binary(recipient) and id == recipient) or MapSet.member?(bots, id)
    end)
    |> Enum.map(fn {id, label} ->
      name =
        cond do
          is_binary(label) and String.upcase(label) != String.upcase(id) -> label
          is_binary(user_names[id]) and user_names[id] != "" -> user_names[id]
          true -> nil
        end

      if is_binary(name), do: "@#{name} (#{id})", else: id
    end)
  end

  def mentioned_other_users(_item, _facts, _member_identity), do: []

  @doc """
  Structural Slack addressing classification for a watched-channel
  (`posted_where_your_work_is`) matter based purely on Slack protocol facts
  (user IDs, broadcasts, and thread participation):

    * `:addressed` — owner was directly involved, `@mentioned`, broadcasted to,
      or the linked thread is truncated or bot-only (fail open).
    * `:other_users` — head message explicitly `@mentions` other user ID(s)
      without addressing or broadcasting to the owner.
    * `:other_thread` — complete linked thread with other human participant(s)
      where `owner_in_thread == false`.
    * `:unaddressed_group` — open watched-channel message with no owner mention
      or broadcast.
    * `nil` — not a watched-channel Slack matter or owner identity unavailable.
  """
  def slack_audience(
        %{"toolkit" => "slack", "relationship" => "posted_where_your_work_is"} = item,
        %{} = member_identity
      )
      when map_size(member_identity) > 0 do
    case recipient_id(item, member_identity) do
      nil ->
        nil

      recipient ->
        {head_mentions, head_broadcast?} = slack_mentions(item)
        head_ids = Enum.map(head_mentions, &elem(&1, 0))
        bots = bot_user_ids(item)

        head_other_ids =
          Enum.reject(head_ids, fn id -> id == recipient or MapSet.member?(bots, id) end)

        slack_threads = linked_slack_threads(item)

        cond do
          head_broadcast? or recipient in head_ids ->
            :addressed

          Enum.any?(matter_entries(item), &entry_addresses_member?(&1, recipient)) ->
            :addressed

          Enum.any?(slack_threads, &thread_open_to_member?/1) ->
            :addressed

          head_other_ids != [] ->
            :other_users

          slack_threads != [] and Enum.all?(slack_threads, &other_human_thread?/1) ->
            :other_thread

          true ->
            :unaddressed_group
        end
    end
  end

  def slack_audience(_item, _member_identity), do: nil

  defp linked_slack_threads(item) do
    item["linked"]
    |> List.wrap()
    |> Enum.filter(&match?(%{"kind" => "slack_thread"}, &1))
  end

  defp entry_addresses_member?(entry, recipient) do
    entry_recipient = blank_to_nil(entry["recipient"]) || recipient
    entry_relationship = entry["relationship"]
    {mentions, broadcast?} = slack_mentions(entry)
    ids = Enum.map(mentions, &elem(&1, 0))

    (is_binary(entry_relationship) and entry_relationship != "posted_where_your_work_is") or
      broadcast? or
      (is_binary(entry_recipient) and entry_recipient in ids)
  end

  defp thread_open_to_member?(%{} = thread) do
    thread["owner_in_thread"] != false or
      thread["has_broadcast"] == true or
      thread["human_participants"] == [] or
      thread_texts_have_broadcast?(thread)
  end

  defp thread_texts_have_broadcast?(thread) do
    root = if is_map(thread["root"]), do: [thread["root"]], else: []
    latest = Enum.filter(List.wrap(thread["latest"]), &is_map/1)
    Enum.any?(root ++ latest, &Comma.ProviderDisplay.slack_broadcast?(&1["text"]))
  end

  defp other_human_thread?(%{
         "replies" => replies,
         "owner_in_thread" => false,
         "human_participants" => [_ | _]
       })
       when is_integer(replies) and replies >= 1,
       do: true

  defp other_human_thread?(_thread), do: false

  def recipient_display_name(item, facts, member_identity) do
    recipient = recipient_id(item, member_identity)
    user_names = if is_map(facts["userNames"]), do: facts["userNames"], else: %{}

    cond do
      is_nil(recipient) ->
        nil

      is_binary(user_names[recipient]) and user_names[recipient] != "" ->
        user_names[recipient]

      is_map(member_identity) ->
        member_identity
        |> Map.get("accounts", [])
        |> List.wrap()
        |> Enum.find_value(fn
          %{"userId" => ^recipient, "name" => name} when is_binary(name) and name != "" -> name
          _ -> nil
        end)

      true ->
        nil
    end
  end

  defp member_slack_user_id(%{"accounts" => accounts}) when is_list(accounts) do
    Enum.find_value(accounts, fn
      %{"toolkit" => "slack", "userId" => id} -> Comma.ProactiveText.blank_to_nil(id)
      _ -> nil
    end)
  end

  defp member_slack_user_id(_identity), do: nil

  defp bot_user_ids(item, facts \\ nil) do
    raw =
      case facts do
        %{"botUserIds" => list} when is_list(list) -> list
        _ -> get_in(item, ["facts", "botUserIds"])
      end

    raw
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  defp blank_to_nil(value), do: Comma.ProactiveText.blank_to_nil(value)
end
