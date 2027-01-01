defmodule SalixIM.Provider.Slack.QuestionCard do
  @moduledoc """
  Slack shows one-click buttons for 1 to 3 single-select options with labels
  of at most 24 characters. It lists option details above the buttons and
  marks the recommended button as `primary`. For longer labels or 4 to 6
  options, Slack shows radio buttons and a confirm button. The recommended
  option comes last and is preselected on radio buttons. Text questions
  use a field and a send button. After a press on `/v1/im/slack/interactions`,
  the message shows who answered and what they chose.

  The blocks are the runtime's own: the send operations still refuse any
  interactive block an Agent writes.
  """

  alias SalixIM.QuestionCard

  @send "bft_question_send"
  @pick "bft_question_pick"
  @one_click_prefix "bft_question_pick_"
  @field "bft_question_text"
  @actions_block "bft_question_actions"
  @waiting_block "bft_question_waiting"
  @details_block "bft_question_details"
  @one_click_max_options 3
  @one_click_label_chars 24
  @option_chars 75
  @value_chars 2000
  @v1_prefix "v1:"
  @v1_locales ~w(en zh-CN)

  @doc "Option details, the optional decider mention, and the question controls."
  @spec blocks(map()) :: [map()]
  def blocks(question) do
    if one_click_buttons?(question) do
      options = question["options"]
      locale = question["locale"]

      one_click_detail_blocks(options, locale) ++
        waiting_blocks(question) ++ [one_click_actions(options, locale)]
    else
      waiting_blocks(question) ++ question_blocks(question)
    end
  end

  defp waiting_blocks(%{"assignee" => assignee, "locale" => locale}) when is_binary(assignee),
    do: [
      %{
        "type" => "context",
        "block_id" => @waiting_block,
        "elements" => [
          %{"type" => "mrkdwn", "text" => "⏳ " <> QuestionCard.waiting(locale, "<@#{assignee}>")}
        ]
      }
    ]

  defp waiting_blocks(_question), do: []

  defp one_click_detail_blocks(options, locale) do
    separator = if locale == "zh-CN", do: "：", else: ": "

    lines =
      for option <- options, detail = trim(option["detail"]), detail != "" do
        "- **#{inline(option["label"])}**#{separator}#{inline(detail)}"
      end

    case lines do
      [] ->
        []

      _ ->
        [%{"type" => "markdown", "block_id" => @details_block, "text" => Enum.join(lines, "\n")}]
    end
  end

  defp inline(text), do: text |> String.replace(~r/\R+/u, " ") |> escape()

  defp one_click_actions(options, locale) do
    elements =
      options
      |> Enum.with_index()
      |> Enum.map(fn {option, index} ->
        button = %{
          "type" => "button",
          "action_id" => @one_click_prefix <> Integer.to_string(index),
          "text" => plain(option["label"]),
          "value" => one_click_value(option["label"], locale)
        }

        if option["recommended"] == true,
          do: Map.put(button, "style", "primary"),
          else: button
      end)

    %{"type" => "actions", "block_id" => @actions_block, "elements" => elements}
  end

  defp question_blocks(%{"type" => "options", "options" => options, "locale" => locale}),
    do: radio_question_blocks(options, locale)

  defp question_blocks(%{"type" => "text", "placeholder" => placeholder, "locale" => locale}) do
    hint = if placeholder == "", do: QuestionCard.label(locale, :placeholder), else: placeholder

    [
      %{
        "type" => "input",
        "block_id" => @field,
        "dispatch_action" => false,
        "label" => plain(QuestionCard.label(locale, :answer)),
        "element" => %{
          "type" => "plain_text_input",
          "action_id" => @field,
          "multiline" => true,
          "placeholder" => plain(String.slice(hint, 0, 150))
        }
      },
      %{
        "type" => "actions",
        "block_id" => @actions_block,
        "elements" => [
          send_button(QuestionCard.label(locale, :send), Jason.encode!(%{"k" => locale}))
        ]
      }
    ]
  end

  defp radio_question_blocks(options, locale) do
    labels = Enum.map(options, & &1["label"])
    details = Enum.map(options, & &1["detail"])

    long? =
      Enum.any?(labels ++ details, &over_option_limit?/1)

    choices =
      options
      |> Enum.with_index()
      |> Enum.map(fn {option, index} ->
        %{"text" => plain(cut(option["label"])), "value" => Integer.to_string(index)}
        |> then(fn choice ->
          if long? or option["detail"] == "",
            do: choice,
            else: Map.put(choice, "description", plain(option["detail"]))
        end)
      end)

    pick = %{"type" => "radio_buttons", "action_id" => @pick, "options" => choices}

    pick =
      case Enum.find_index(options, & &1["recommended"]) do
        nil -> pick
        index -> Map.put(pick, "initial_option", Enum.at(choices, index))
      end

    # The labels go with the button, as an option's value is only its place;
    # fall back to an unescaped length-prefixed encoding when JSON escaping
    # pushes valid normalized labels past Slack's 2,000-codepoint button limit.
    sent = encode_radio_value(labels, locale)

    listed =
      if long?,
        do: [
          %{
            "type" => "markdown",
            "text" =>
              Enum.map_join(options, "\n\n", fn option ->
                "**#{escape(option["label"])}**" <>
                  if(option["detail"] == "", do: "", else: "\n" <> escape(option["detail"]))
              end)
          }
        ],
        else: []

    listed ++
      [
        %{
          "type" => "actions",
          "block_id" => @actions_block,
          "elements" => [pick, send_button(QuestionCard.label(locale, :confirm), sent)]
        }
      ]
  end

  defp one_click_buttons?(
         %{"type" => "options", "options" => options, "locale" => locale} = question
       )
       when is_list(options) do
    question["multiple"] != true and
      length(options) in 1..@one_click_max_options and
      Enum.all?(options, fn option ->
        label = option["label"]
        detail = option["detail"]

        is_binary(label) and
          String.trim(label) != "" and
          (is_nil(detail) or is_binary(detail)) and
          String.length(label) <= @one_click_label_chars and
          codepoint_count(label) <= @option_chars and
          codepoint_count(one_click_value(label, locale)) <= @value_chars
      end)
  end

  defp one_click_buttons?(_question), do: false

  defp one_click_value(label, locale), do: Jason.encode!(%{"a" => label, "k" => locale})

  defp send_button(text, value),
    do: %{
      "type" => "button",
      "action_id" => @send,
      "text" => plain(text),
      "style" => "primary",
      "value" => value
    }

  @doc "Whether an interaction payload is a press on a question card, choosing included."
  @spec action?(map()) :: boolean()
  def action?(%{"actions" => actions}) when is_list(actions),
    do:
      Enum.any?(actions, fn action ->
        is_map(action) and
          (action["action_id"] in [@send, @pick] or one_click_action?(action))
      end)

  def action?(_payload), do: false

  @doc """
  What a press answers:

    * `:choosing` for choosing an option before sending it;
    * `{:empty, locale, key}` when nothing was chosen or written;
    * `{:ok, said, locale}` with the option's label or the words written.
  """
  @spec answer(map()) :: :choosing | {:empty, String.t(), atom()} | {:ok, String.t(), String.t()}
  def answer(payload) do
    actions = payload["actions"] || []

    cond do
      action = Enum.find(actions, &one_click_action?/1) ->
        one_click_answer(action)

      action = Enum.find(actions, &(is_map(&1) and &1["action_id"] == @send)) ->
        send_answer(action, payload)

      true ->
        :choosing
    end
  end

  defp one_click_action?(%{"action_id" => @one_click_prefix <> suffix}) when suffix != "",
    do: true

  defp one_click_action?(_action), do: false

  defp one_click_answer(action) do
    sent = decode_action_value(action)
    locale = sent["k"]

    said =
      case trim(sent["a"]) do
        "" -> trim(at(action, ["text", "text"]))
        answer -> answer
      end

    if said == "", do: {:empty, locale, :choose_first}, else: {:ok, said, locale}
  end

  defp send_answer(action, payload) do
    sent = decode_action_value(action)
    locale = sent["k"]
    values = payload |> at(["state", "values"]) |> map() |> Map.values()

    case Enum.find_value(values, &at(&1, [@field])) do
      %{} = field ->
        said = trim(field["value"])
        if said == "", do: {:empty, locale, :empty}, else: {:ok, said, locale}

      _none ->
        option = Enum.find_value(values, &at(&1, [@pick, "selected_option"]))

        said =
          with %{"value" => index} <- option,
               {index, ""} <- Integer.parse(to_string(index)),
               label when is_binary(label) <- Enum.at(List.wrap(sent["l"]), index) do
            label
          else
            _ -> trim(at(option, ["text", "text"]))
          end

        if said == "", do: {:empty, locale, :choose_first}, else: {:ok, said, locale}
    end
  end

  defp encode_radio_value(labels, locale) do
    raw = Jason.encode!(%{"l" => labels, "k" => locale})

    if codepoint_count(raw) <= @value_chars do
      raw
    else
      safe_locale = if locale in @v1_locales, do: locale, else: "en"

      v1 =
        @v1_prefix <>
          safe_locale <>
          ":" <> Enum.map_join(labels, "", fn label -> "#{byte_size(label)}:#{label}" end)

      if codepoint_count(v1) <= @value_chars,
        do: v1,
        else: Jason.encode!(%{"k" => safe_locale})
    end
  end

  defp decode_action_value(action) do
    case action["value"] do
      @v1_prefix <> rest ->
        decode_v1_value(rest)

      raw when is_binary(raw) ->
        case Jason.decode(raw) do
          {:ok, %{} = sent} -> sent
          _other -> %{}
        end

      _other ->
        %{}
    end
  end

  defp decode_v1_value(rest) do
    with [locale, body] <- String.split(rest, ":", parts: 2),
         true <- locale in @v1_locales,
         {:ok, labels} <- parse_v1_labels(body, []),
         true <- labels != [] do
      %{"k" => locale, "l" => labels}
    else
      _other -> %{}
    end
  end

  defp parse_v1_labels("", acc), do: {:ok, Enum.reverse(acc)}

  defp parse_v1_labels(body, acc) do
    with [len_str, tail] <- String.split(body, ":", parts: 2),
         {:ok, len} <- parse_non_neg_int(len_str),
         true <- byte_size(tail) >= len,
         <<label::binary-size(^len), rest::binary>> <- tail,
         true <- String.valid?(label) do
      parse_v1_labels(rest, [label | acc])
    else
      _other -> :error
    end
  end

  defp parse_non_neg_int(str) when is_binary(str) and byte_size(str) > 0 do
    if all_ascii_digits?(str), do: {:ok, String.to_integer(str)}, else: :error
  end

  defp parse_non_neg_int(_other), do: :error

  defp all_ascii_digits?(<<>>), do: true
  defp all_ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: all_ascii_digits?(rest)
  defp all_ascii_digits?(_other), do: false

  @doc """
  The answered message: its own blocks without the question's (and without
  the line that waits for the decider), and who answered what; nothing to
  press any more.
  """
  @spec answered_blocks([map()], String.t(), String.t(), String.t() | nil) :: [map()]
  def answered_blocks(blocks, user_id, said, locale) do
    kept =
      Enum.reject(List.wrap(blocks), fn block ->
        is_map(block) and
          block["block_id"] in [@actions_block, @field, @waiting_block, @details_block]
      end)

    kept ++
      [
        %{
          "type" => "context",
          "elements" => [
            %{
              "type" => "mrkdwn",
              "text" => "✓ " <> QuestionCard.answered(locale, "<@#{user_id}>", escape(said))
            }
          ]
        }
      ]
  end

  defp plain(text), do: %{"type" => "plain_text", "text" => text, "emoji" => true}

  defp over_option_limit?(text),
    do: String.length(text) > @option_chars or codepoint_count(text) > @option_chars

  defp codepoint_count(text), do: length(String.to_charlist(text))

  defp cut(text) do
    if over_option_limit?(text) do
      truncate_graphemes(String.graphemes(text), @option_chars - 1, 0, []) <> "…"
    else
      text
    end
  end

  defp truncate_graphemes([], _max_codepoints, _used, acc),
    do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp truncate_graphemes([grapheme | rest], max_codepoints, used, acc) do
    next_used = used + codepoint_count(grapheme)

    if next_used <= max_codepoints do
      truncate_graphemes(rest, max_codepoints, next_used, [grapheme | acc])
    else
      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  # Slack reads &, < and > in mrkdwn as its own.
  defp escape(text),
    do:
      text
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp at(value, []), do: value
  defp at(%{} = map, [key | rest]), do: at(Map.get(map, key), rest)
  defp at(_value, _path), do: nil

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_value), do: ""
end
