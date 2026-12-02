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

  @slack_user_mention_re ~r/<@([UW][A-Z0-9]+)(?:\|([^>]*))?>/
  @slack_broadcast_re ~r/<!(here|channel|everyone|subteam\^[A-Z0-9]+)(?:\|[^>]*)?>/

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

    mentions =
      @slack_user_mention_re
      |> Regex.scan(raw)
      |> Enum.map(fn
        [_, id] -> {id, nil}
        [_, id, label] -> {id, blank_to_nil(label)}
      end)
      |> Enum.uniq_by(&elem(&1, 0))

    {mentions, Regex.match?(@slack_broadcast_re, raw)}
  end

  def mentioned_other_users(%{"toolkit" => "slack"} = item, facts, member_identity) do
    recipient = recipient_id(item, member_identity)
    user_names = if is_map(facts["userNames"]), do: facts["userNames"], else: %{}
    {mentions, _broadcast?} = slack_mentions(item)

    mentions
    |> Enum.reject(fn {id, _label} -> is_binary(recipient) and id == recipient end)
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

  def addressed_to_others_only?(
        %{"toolkit" => "slack", "relationship" => "posted_where_your_work_is"} = item,
        %{} = member_identity
      )
      when map_size(member_identity) > 0 do
    recipient = recipient_id(item, member_identity)
    head_facts = item["facts"] || %{}
    {head_mentions, head_broadcast?} = slack_mentions(item)
    head_ids = Enum.map(head_mentions, &elem(&1, 0))
    head_other_ids = Enum.reject(head_ids, &(&1 == recipient))

    if is_nil(recipient) or head_other_ids == [] or head_broadcast? or recipient in head_ids do
      false
    else
      not Enum.any?(
        matter_entries(item),
        &addresses_or_names_member?(&1, recipient, head_facts, member_identity)
      )
    end
  end

  def addressed_to_others_only?(_item, _member_identity), do: false

  def uninvolved_other_thread?(
        %{"toolkit" => "slack", "relationship" => "posted_where_your_work_is"} = item,
        %{} = member_identity
      )
      when map_size(member_identity) > 0 do
    recipient = recipient_id(item, member_identity)
    head_facts = item["facts"] || %{}

    slack_threads =
      item["linked"]
      |> List.wrap()
      |> Enum.filter(&match?(%{"kind" => "slack_thread"}, &1))

    if is_nil(recipient) or slack_threads == [] or
         not Enum.all?(slack_threads, &other_human_uninvolved_thread?/1) do
      false
    else
      thread_texts =
        Enum.flat_map(slack_threads, fn thread ->
          root = if is_map(thread["root"]), do: [thread["root"]], else: []
          latest = Enum.filter(List.wrap(thread["latest"]), &is_map/1)
          root ++ latest
        end)

      not Enum.any?(
        matter_entries(item),
        &addresses_or_names_member?(&1, recipient, head_facts, member_identity)
      ) and
        not Enum.any?(thread_texts, fn msg ->
          text = msg["text"]

          (is_binary(text) and Regex.match?(@slack_broadcast_re, text)) or
            text_names_member?(text, member_identity, head_facts)
        end)
    end
  end

  def uninvolved_other_thread?(_item, _member_identity), do: false

  def unaddressed_group_message?(
        %{"toolkit" => "slack", "relationship" => "posted_where_your_work_is"} = item,
        %{} = member_identity
      )
      when map_size(member_identity) > 0 do
    recipient = recipient_id(item, member_identity)
    head_facts = item["facts"] || %{}
    linked = List.wrap(item["linked"])
    slack_threads = Enum.filter(linked, &match?(%{"kind" => "slack_thread"}, &1))
    channel_afters = Enum.filter(linked, &match?(%{"kind" => "slack_channel_after"}, &1))

    cond do
      is_nil(recipient) ->
        false

      addressed_to_others_only?(item, member_identity) ->
        false

      uninvolved_other_thread?(item, member_identity) ->
        false

      Enum.any?(slack_threads, &bot_only_slack_thread?/1) ->
        false

      Enum.any?(slack_threads, &thread_involves_or_unknown?/1) ->
        false

      Enum.any?(
        matter_entries(item),
        &addresses_or_names_member?(&1, recipient, head_facts, member_identity)
      ) ->
        false

      linked_slack_texts_address_member?(
        slack_threads,
        channel_afters,
        recipient,
        member_identity,
        head_facts
      ) ->
        false

      true ->
        true
    end
  end

  def unaddressed_group_message?(_item, _member_identity), do: false

  defp bot_only_slack_thread?(%{"human_participants" => []}), do: true
  defp bot_only_slack_thread?(_thread), do: false

  defp thread_involves_or_unknown?(%{} = thread) do
    thread["owner_in_thread"] != false or thread["has_broadcast"] == true or
      thread["owner_named"] == true
  end

  defp linked_slack_texts_address_member?(
         slack_threads,
         channel_afters,
         recipient,
         member_identity,
         facts
       ) do
    thread_msgs =
      Enum.flat_map(slack_threads, fn thread ->
        root = if is_map(thread["root"]), do: [thread["root"]], else: []
        latest = Enum.filter(List.wrap(thread["latest"]), &is_map/1)
        root ++ latest
      end)

    channel_msgs =
      Enum.flat_map(channel_afters, fn after_item ->
        Enum.filter(List.wrap(after_item["first"]), &is_map/1)
      end)

    Enum.any?(thread_msgs ++ channel_msgs, fn msg ->
      text = msg["text"]

      is_binary(text) and
        (Regex.match?(@slack_broadcast_re, text) or
           text_mentions_user?(text, recipient) or
           text_names_member?(text, member_identity, facts))
    end)
  end

  defp text_mentions_user?(text, recipient)
       when is_binary(text) and is_binary(recipient) and recipient != "" do
    @slack_user_mention_re
    |> Regex.scan(text)
    |> Enum.any?(fn
      [_, ^recipient | _] -> true
      _ -> false
    end)
  end

  defp text_mentions_user?(_text, _recipient), do: false

  defp other_human_uninvolved_thread?(
         %{
           "kind" => "slack_thread",
           "replies" => replies,
           "owner_in_thread" => false,
           "human_participants" => [_ | _]
         } = thread
       )
       when is_integer(replies) and replies >= 1 do
    thread["has_broadcast"] != true and thread["owner_named"] != true
  end

  defp other_human_uninvolved_thread?(_thread), do: false

  defp addresses_or_names_member?(entry, recipient, fallback_facts, member_identity) do
    entry_recipient = blank_to_nil(entry["recipient"]) || recipient
    entry_relationship = entry["relationship"]
    {mentions, broadcast?} = slack_mentions(entry)
    ids = Enum.map(mentions, &elem(&1, 0))

    (is_binary(entry_relationship) and entry_relationship != "posted_where_your_work_is") or
      broadcast? or
      (is_binary(entry_recipient) and entry_recipient in ids) or
      names_member_in_text?(entry, member_identity, fallback_facts)
  end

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

  defp names_member_in_text?(item, %{} = member_identity, fallback_facts) do
    facts = item["facts"] || fallback_facts || %{}

    [item["title"], item["excerpt"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
    |> text_names_member?(member_identity, facts)
  end

  defp names_member_in_text?(_item, _member_identity, _fallback_facts), do: false

  def text_names_member?(text, %{} = member_identity, facts)
      when is_binary(text) and map_size(member_identity) > 0 do
    facts = facts || %{}
    {ci_aliases, cs_tokens} = member_identity_aliases(member_identity)

    # Strip explicit `<@U...>` mentions before humanizing so resolving another
    # user's ID whose display name matches this member cannot flip the check.
    # Also mask other users' distinct display names (e.g. "Lin Tao" for member
    # "Lin Wei", or "陈明远" for "陈明") so shared surnames or prefixes in
    # another teammate's name do not falsely count as naming this member.
    haystack_raw =
      text
      |> String.replace(@slack_user_mention_re, " ")
      |> Comma.ProviderDisplay.humanize_text(facts)
      |> mask_other_person_names(text, facts, member_identity, ci_aliases)

    haystack_down = String.downcase(haystack_raw)

    Enum.any?(ci_aliases, fn alias_name ->
      down = String.downcase(alias_name)
      alias_in_text?(haystack_down, down, false)
    end) or
      Enum.any?(cs_tokens, fn token ->
        alias_in_text?(haystack_raw, token, true)
      end)
  end

  def text_names_member?(_text, _member_identity, _facts), do: false

  defp mask_other_person_names(haystack, original_text, facts, member_identity, ci_aliases) do
    recipient = member_slack_user_id(member_identity)

    own_display =
      case facts["userNames"] do
        %{} = map when is_binary(recipient) -> [map[recipient]]
        _ -> []
      end

    own_names =
      (ci_aliases ++ own_display)
      |> Enum.map(&blank_to_nil/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new(&String.downcase/1)

    user_map_names =
      case facts["userNames"] do
        %{} = map ->
          for {id, name} <- map,
              is_binary(name),
              is_nil(recipient) or id != recipient,
              do: name

        _ ->
          []
      end

    inline_labels =
      @slack_user_mention_re
      |> Regex.scan(original_text)
      |> Enum.flat_map(fn
        [_, id, label] when is_binary(label) and (is_nil(recipient) or id != recipient) ->
          if String.upcase(label) != String.upcase(id), do: [label], else: []

        _ ->
          []
      end)

    author_name =
      case blank_to_nil(facts["author"]) do
        author when is_binary(author) -> [author]
        nil -> []
      end

    (user_map_names ++ inline_labels ++ author_name)
    |> Enum.map(&blank_to_nil/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&maskable_other_name?(&1, own_names))
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.reduce(haystack, &mask_name_in_text(&2, &1))
  end

  defp maskable_other_name?(name, own_names) do
    down = String.downcase(name)

    not MapSet.member?(own_names, down) and
      if Regex.match?(~r/^[A-Za-z0-9._ -]+$/u, name) do
        # Only mask multi-word Latin full names (e.g. "Lin Tao") so a single-word
        # nickname cannot shadow an unrelated mention of the member.
        length(String.split(name, ~r/\s+/u, trim: true)) >= 2
      else
        String.length(name) >= 2
      end
  end

  defp mask_name_in_text(haystack, name) do
    if Regex.match?(~r/^[A-Za-z0-9._ -]+$/u, name) do
      pattern = "(?:^|[^\\p{L}\\p{N}_])#{Regex.escape(name)}(?:$|[^\\p{L}\\p{N}_])"

      case Regex.compile(pattern, "iu") do
        {:ok, regex} ->
          Regex.replace(regex, haystack, fn full ->
            leading =
              case Regex.run(~r/^[^\p{L}\p{N}_]/u, full) do
                [c] -> c
                _ -> ""
              end

            trailing =
              case Regex.run(~r/[^\p{L}\p{N}_]$/u, full) do
                [c] -> c
                _ -> ""
              end

            leading <> " " <> trailing
          end)

        _ ->
          haystack
      end
    else
      String.replace(haystack, name, " ")
    end
  end

  defp alias_in_text?(haystack, alias_name, case_sensitive?) do
    if Regex.match?(~r/^[A-Za-z0-9._ -]+$/u, alias_name) do
      pattern =
        if case_sensitive? do
          escaped = Regex.escape(alias_name)
          upper = Regex.escape(String.upcase(alias_name))
          "(?:^|[^\\p{L}\\p{N}_])(?:#{escaped}|#{upper})(?:$|[^\\p{L}\\p{N}_])"
        else
          "(?:^|[^\\p{L}\\p{N}_])#{Regex.escape(alias_name)}(?:$|[^\\p{L}\\p{N}_])"
        end

      case Regex.compile(pattern, "u") do
        {:ok, regex} -> Regex.match?(regex, haystack)
        _ -> false
      end
    else
      String.contains?(haystack, alias_name)
    end
  end

  defp member_identity_aliases(%{} = member_identity) do
    email_local =
      case blank_to_nil(member_identity["email"]) do
        email when is_binary(email) ->
          case String.split(email, "@", parts: 2) do
            [local, _domain] when byte_size(local) >= 3 -> [local]
            _ -> []
          end

        nil ->
          []
      end

    account_aliases =
      member_identity
      |> Map.get("accounts", [])
      |> List.wrap()
      |> Enum.flat_map(fn
        %{} = acc ->
          [acc["name"], acc["login"]]
          |> Enum.map(&blank_to_nil/1)
          |> Enum.filter(&usable_account_alias?/1)

        _ ->
          []
      end)

    {full_name, name_tokens} =
      case blank_to_nil(member_identity["name"]) do
        name when is_binary(name) ->
          full = if String.length(name) >= 2, do: [name], else: []

          parts =
            name
            |> String.split(~r/\s+/u, trim: true)
            |> Enum.reject(&(&1 == name))
            |> Enum.filter(&usable_name_part?/1)

          {full, parts}

        nil ->
          {[], []}
      end

    ci_aliases =
      (full_name ++ email_local ++ account_aliases)
      |> Enum.uniq_by(&String.downcase/1)

    {ci_aliases, Enum.uniq(name_tokens)}
  end

  defp usable_account_alias?(value) when is_binary(value) do
    if Regex.match?(~r/^[A-Za-z0-9._ -]+$/u, value),
      do: String.length(value) >= 3,
      else: String.length(value) >= 2
  end

  defp usable_account_alias?(_other), do: false

  defp usable_name_part?(part) when is_binary(part) do
    if Regex.match?(~r/^[A-Za-z0-9._-]+$/u, part),
      do: String.length(part) >= 3 and Regex.match?(~r/^[A-Z]/, part),
      else: String.length(part) >= 2
  end

  defp usable_name_part?(_other), do: false

  defp member_slack_user_id(%{"accounts" => accounts}) when is_list(accounts) do
    Enum.find_value(accounts, fn
      %{"toolkit" => "slack", "userId" => id} -> blank_to_nil(id)
      _ -> nil
    end)
  end

  defp member_slack_user_id(_identity), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_other), do: nil
end
