defmodule SalixIM.Provider.Slack.ThreadHistory do
  @moduledoc false

  import SalixIM.Provider.Util, only: [str: 1]

  alias SalixIM.Provider.Slack.{MessageReferences, Permalink, TableBlocks, TaskCards}

  @skipped_block_types ~w(
    table task_card actions input message_mention button overflow checkboxes radio_buttons
    datepicker timepicker datetimepicker workflow_button static_select external_select
    users_select conversations_select channels_select multi_static_select
    multi_external_select multi_users_select multi_conversations_select
    multi_channels_select plain_text_input email_text_input url_text_input
    number_input rich_text_input file_input
  )
  @skipped_block_keys ~w(
    actions accessory element option options initial_option initial_options
    option_groups confirm dispatch_action_config
  )
  @block_text_keys ~w(text alt_text title subtitle body subtext description fallback status)
  @attachment_text_keys ~w(pretext author_name title text footer fallback)
  @max_block_text_chars 64_000

  @spec result(map(), keyword()) :: map()
  def result(response, opts \\ []) when is_map(response) do
    summary_opts = Keyword.take(opts, [:channel_id, :base_url, :keep_channel, :compact])

    case Keyword.get(opts, :before_ts) |> presence() do
      nil ->
        page_result(response, Keyword.get(opts, :exclude_ts), summary_opts)

      before_ts ->
        previous_page_result(
          response,
          before_ts,
          Keyword.fetch!(opts, :limit),
          Keyword.get(opts, :exclude_ts),
          summary_opts
        )
    end
  end

  @spec summary(map(), keyword()) :: map()
  def summary(message, opts \\ []) when is_map(message) do
    message_summary(message, opts)
  end

  @spec previous_messages([map()], String.t(), pos_integer()) :: [map()]
  def previous_messages(messages, before_ts, limit)
      when is_list(messages) and is_binary(before_ts) and is_integer(limit) and limit > 0 do
    messages
    |> first_context(before_ts, limit)
    |> Map.fetch!(:messages)
  end

  @spec first_context([map()], String.t(), pos_integer()) :: %{
          messages: [map()],
          has_more: boolean()
        }
  def first_context(messages, before_ts, limit)
      when is_list(messages) and is_binary(before_ts) and is_integer(limit) and limit > 0 do
    candidates =
      messages
      |> Enum.map(&message_summary/1)
      |> Enum.filter(&ts_before?(&1["ts"], before_ts))
      |> Enum.sort_by(&ts_sort_key(&1["ts"]))

    %{messages: Enum.take(candidates, limit), has_more: length(candidates) > limit}
  end

  @spec recent_context([map()], String.t(), pos_integer()) :: %{
          messages: [map()],
          has_more: boolean()
        }
  def recent_context(messages, before_ts, limit)
      when is_list(messages) and is_binary(before_ts) and is_integer(limit) and limit > 0 do
    candidates =
      messages
      |> Enum.map(&message_summary/1)
      |> Enum.filter(&ts_before?(&1["ts"], before_ts))
      |> Enum.sort_by(&ts_sort_key(&1["ts"]), :desc)

    %{
      messages: candidates |> Enum.take(limit) |> Enum.reverse(),
      has_more: length(candidates) > limit
    }
  end

  @spec valid_timestamp?(term()) :: boolean()
  def valid_timestamp?(value), do: match?({_seconds, _micros}, ts_sort_key(value))

  defp page_result(response, exclude_ts, summary_opts) do
    %{
      "messages" =>
        response
        |> Map.get("messages", [])
        |> List.wrap()
        |> Enum.map(&message_summary(&1, summary_opts))
        |> Enum.reject(&(&1["ts"] == exclude_ts))
    }
    |> put_boolean("has_more", response["has_more"])
    |> put_present("next_cursor", next_cursor(response))
  end

  defp previous_page_result(response, before_ts, limit, exclude_ts, summary_opts) do
    candidates =
      response
      |> Map.get("messages", [])
      |> List.wrap()
      |> Enum.map(&message_summary(&1, summary_opts))
      |> Enum.filter(&ts_before?(&1["ts"], before_ts))
      |> Enum.reject(&(&1["ts"] == exclude_ts))
      |> Enum.sort_by(&ts_sort_key(&1["ts"]))

    messages = Enum.take(candidates, limit)
    cursor = next_cursor(response)

    has_more =
      presence(cursor) != nil or
        (messages != [] and
           (response["has_more"] == true or length(candidates) > length(messages)))

    %{
      "messages" => messages,
      "has_more" => has_more
    }
    |> put_when(has_more, "next_cursor", cursor)
  end

  defp message_summary(message, opts \\ []) do
    if Keyword.get(opts, :compact) == true,
      do: compact_summary(message),
      else: full_summary(message, opts)
  end

  # Bounded metadata only: no text, blocks, file URLs, tables, permalink or
  # reactions (`MessageRead` compact reads).
  defp compact_summary(message) do
    %{
      "ts" => str(message["ts"]),
      "has_files" => message["files"] |> List.wrap() |> Enum.any?(&is_map/1)
    }
    |> put_present("thread_ts", message["thread_ts"])
    |> put_present("user", message["user"])
    |> put_present("bot_id", message["bot_id"])
    |> put_present("subtype", message["subtype"])
    |> put_present("edited_ts", edited_ts(message["edited"]))
    |> then(fn base ->
      case message["reply_count"] do
        count when is_integer(count) and count >= 0 -> Map.put(base, "reply_count", count)
        _other -> base
      end
    end)
  end

  defp full_summary(message, opts) do
    base =
      Map.take(message, [
        "type",
        "subtype",
        "user",
        "username",
        "bot_id",
        "text",
        "ts",
        "thread_ts",
        "reply_count"
      ])

    # File history keeps metadata; selected bytes are staged by slack.fetch_file.
    # Native Task output and forwarded references keep bounded visible text and
    # visible output links. Tables keep their cells as Markdown. Raw blocks,
    # actions and private file URLs stay out.
    base
    |> maybe_put_block_text(message)
    |> maybe_put_channel(message, opts)
    |> maybe_put_permalink(message, opts)
    |> maybe_put_reactions(message["reactions"])
    |> maybe_put_files(message["files"])
    |> maybe_put_tables(TableBlocks.from_message(message))
    |> maybe_put_source_references(MessageReferences.from_message(message))
    |> maybe_put_task_cards(TaskCards.from_message(message))
  end

  defp maybe_put_block_text(base, message) do
    raw_blocks = message["blocks"]
    raw_attachments = message["attachments"]

    if (is_list(raw_blocks) and raw_blocks != []) or
         (is_list(raw_attachments) and raw_attachments != []) do
      base_text = if is_binary(base["text"]), do: base["text"], else: ""

      extra =
        (block_fragments(raw_blocks) ++ attachment_fragments(raw_attachments))
        |> Enum.map(&(&1 |> scrub_private_file_urls() |> String.trim()))
        |> Enum.reject(&(&1 == ""))
        |> then(fn fragments ->
          if base_text == "",
            do: fragments,
            else: Enum.reject(fragments, &String.contains?(base_text, &1))
        end)
        |> Enum.uniq()
        |> Enum.join("\n")
        |> String.slice(0, @max_block_text_chars)

      case extra do
        "" ->
          base

        _ ->
          Map.put(base, "text", if(base_text == "", do: extra, else: base_text <> "\n" <> extra))
      end
    else
      base
    end
  end

  defp block_fragments(list) when is_list(list), do: Enum.flat_map(list, &block_fragments/1)

  defp block_fragments(%{"type" => type}) when type in @skipped_block_types, do: []

  defp block_fragments(%{"type" => "user", "user_id" => id}) when is_binary(id) and id != "",
    do: ["<@#{id}>"]

  defp block_fragments(%{"type" => "channel", "channel_id" => id})
       when is_binary(id) and id != "",
       do: ["<##{id}>"]

  defp block_fragments(%{"type" => "usergroup", "usergroup_id" => id})
       when is_binary(id) and id != "",
       do: ["<!subteam^#{id}>"]

  defp block_fragments(%{"type" => "broadcast", "range" => range})
       when is_binary(range) and range != "",
       do: ["<!#{range}>"]

  defp block_fragments(%{"type" => "emoji", "name" => name}) when is_binary(name) and name != "",
    do: [":#{name}:"]

  defp block_fragments(%{"type" => "link"} = link) do
    url = if is_binary(link["url"]), do: String.trim(link["url"]), else: ""
    text = if is_binary(link["text"]), do: String.trim(link["text"]), else: ""

    cond do
      private_file_url?(url) ->
        if text != "" and not private_file_url?(text), do: [text], else: []

      text != "" ->
        [text]

      url != "" ->
        [url]

      true ->
        []
    end
  end

  defp block_fragments(%{} = map) do
    direct =
      Enum.flat_map(@block_text_keys, fn key ->
        case Map.get(map, key) do
          value when is_binary(value) -> [value]
          _ -> []
        end
      end)

    nested =
      map
      |> Map.keys()
      |> Enum.sort()
      |> Enum.flat_map(fn key ->
        cond do
          key in @skipped_block_keys ->
            []

          true ->
            case Map.get(map, key) do
              value when is_map(value) or is_list(value) -> block_fragments(value)
              _ -> []
            end
        end
      end)

    direct ++ nested
  end

  defp block_fragments(_other), do: []

  defp attachment_fragments(list) when is_list(list) do
    list
    |> Enum.reject(&match?(%{"is_msg_unfurl" => true}, &1))
    |> Enum.flat_map(&attachment_entry_fragments/1)
  end

  defp attachment_fragments(_other), do: []

  defp attachment_entry_fragments(%{} = att) do
    direct =
      Enum.flat_map(@attachment_text_keys, fn key ->
        case Map.get(att, key) do
          value when is_binary(value) -> [value]
          _ -> []
        end
      end)

    fields =
      case att["fields"] do
        list when is_list(list) ->
          Enum.flat_map(list, fn
            %{} = field ->
              Enum.flat_map(["title", "value"], fn key ->
                case Map.get(field, key) do
                  value when is_binary(value) -> [value]
                  _ -> []
                end
              end)

            _ ->
              []
          end)

        _ ->
          []
      end

    blocks =
      case att["blocks"] do
        list when is_list(list) -> block_fragments(list)
        _ -> []
      end

    direct ++ fields ++ blocks
  end

  defp attachment_entry_fragments(_other), do: []

  defp private_file_url?(str) when is_binary(str),
    do: String.contains?(String.downcase(str), "files.slack.com")

  defp scrub_private_file_urls(text) when is_binary(text) do
    text
    |> then(fn str ->
      Regex.replace(
        ~r/<https?:\/\/[^|>]*files\.slack\.com[^|>]*\|([^>]+)>/iu,
        str,
        fn _full, label ->
          if private_file_url?(label), do: "", else: label
        end
      )
    end)
    |> String.replace(~r/<https?:\/\/[^>]*files\.slack\.com[^>]*>/iu, "")
    |> String.replace(~r/https?:\/\/\S*files\.slack\.com\S*/iu, "")
  end

  defp maybe_put_channel(base, message, opts) do
    if Keyword.get(opts, :keep_channel) == true do
      put_present(base, "channel", message["channel"] || Keyword.get(opts, :channel_id))
    else
      base
    end
  end

  defp maybe_put_permalink(base, message, opts) do
    base_url = Keyword.get(opts, :base_url)
    channel_id = presence(message["channel"] || Keyword.get(opts, :channel_id))

    if is_binary(base_url) and is_binary(channel_id) do
      case Permalink.build(base_url, channel_id, message["ts"], message["thread_ts"]) do
        url when is_binary(url) -> Map.put(base, "permalink", url)
        nil -> base
      end
    else
      base
    end
  end

  defp maybe_put_reactions(base, reactions) when is_list(reactions) do
    compact =
      Enum.reduce(reactions, [], fn
        %{"name" => name} = reaction, acc when is_binary(name) and name != "" ->
          users = Enum.filter(List.wrap(reaction["users"]), &is_binary/1)

          count =
            case reaction["count"] do
              n when is_integer(n) and n > 0 -> n
              _ -> length(users)
            end

          if count > 0 do
            entry = %{"name" => name, "count" => count}
            entry = if users != [], do: Map.put(entry, "users", Enum.take(users, 10)), else: entry
            [entry | acc]
          else
            acc
          end

        _other, acc ->
          acc
      end)
      |> Enum.reverse()

    case compact do
      [] -> base
      list -> Map.put(base, "reactions", list)
    end
  end

  defp maybe_put_reactions(base, _reactions), do: base

  defp maybe_put_files(base, files) do
    case files |> List.wrap() |> Enum.filter(&is_map/1) do
      [] -> base
      files -> Map.put(base, "files", Enum.map(files, &file_metadata/1))
    end
  end

  defp maybe_put_tables(base, []), do: base
  defp maybe_put_tables(base, tables), do: Map.put(base, "tables", tables)

  defp maybe_put_task_cards(base, []), do: base
  defp maybe_put_task_cards(base, cards), do: Map.put(base, "task_cards", cards)

  defp maybe_put_source_references(base, []), do: base

  defp maybe_put_source_references(base, references),
    do: Map.put(base, "source_references", references)

  defp file_metadata(file) do
    %{
      "id" => str(file["id"]),
      "name" => str(file["name"]),
      "mimetype" => SalixIM.SlackFiles.mime(file),
      "size" => file["size"]
    }
  end

  defp edited_ts(%{"ts" => ts}) when is_binary(ts), do: ts
  defp edited_ts(_edited), do: nil

  defp ts_before?(value, before_ts) do
    case {ts_sort_key(value), ts_sort_key(before_ts)} do
      {{seconds, micros}, {before_seconds, before_micros}} ->
        {seconds, micros} < {before_seconds, before_micros}

      _ ->
        false
    end
  end

  defp ts_sort_key(value) do
    case String.split(str(value), ".", parts: 2) do
      [seconds, micros] ->
        with true <- byte_size(micros) in 1..6,
             {seconds, ""} when seconds >= 0 <- Integer.parse(seconds),
             {micros, ""} when micros >= 0 <-
               micros |> String.pad_trailing(6, "0") |> Integer.parse() do
          {seconds, micros}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp next_cursor(%{"response_metadata" => %{"next_cursor" => cursor}}), do: str(cursor)
  defp next_cursor(_response), do: ""

  defp put_boolean(map, key, value) when is_boolean(value), do: Map.put(map, key, value)
  defp put_boolean(map, _key, _value), do: map

  defp put_present(map, key, value) do
    case presence(value) do
      nil -> map
      value -> Map.put(map, key, value)
    end
  end

  defp put_when(map, true, key, value), do: put_present(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp presence(value) do
    case str(value) do
      "" -> nil
      value -> value
    end
  end
end
