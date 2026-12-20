defmodule SalixVerifiedKernel.Session.Query.Handover do
  @moduledoc false

  alias SalixVerifiedKernel.Session.Data

  @long_chat 20
  @recent_limit 5

  defp pick(value, key) do
    if is_map(value) do
      if Map.has_key?(value, key) do
        Map.get(value, key)
      else
        Data.get_atom_key(value, key)
      end
    else
      nil
    end
  end

  defp text_of(raw) when is_binary(raw) do
    if String.valid?(raw), do: raw, else: ""
  end

  defp text_of(nil), do: ""
  defp text_of(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp text_of(n) when is_integer(n), do: Integer.to_string(n)
  defp text_of(_), do: ""

  defp items(xs) when is_list(xs), do: xs
  defp items(_), do: []

  defp ids(value) do
    value
    |> items()
    |> Enum.map(&text_of/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(", ")
  end

  defp segment(text), do: %{"content" => text}

  def segments(handover) do
    generation = text_of(pick(handover, "generation"))
    reason = text_of(pick(handover, "reason"))
    through = text_of(pick(handover, "handover_through"))
    seq = text_of(pick(handover, "previous_seq_through"))
    clear? = pick(handover, "mode") === "clear"

    head = segment("<context-handover generation=\"#{generation}\" reason=\"#{reason}\">")

    range =
      segment(
        "This is context generation #{generation} of the same Session. The messages through " <>
          "id #{through} (session seq 1..#{seq}) are no longer in front of you. They stay in the Session history."
      )

    guide =
      if clear? do
        segment(
          "People cleared your context: this generation starts without the earlier conversation. " <>
            "Do not read your earlier work back by default. Use history.list, history.search, or history.get " <>
            "only when you need something from it."
        )
      else
        segment(
          "Before you act on what comes below, read back what you need: history.list (newest first; " <>
            "older pages with before_seq), history.search, and history.get."
        )
      end

    pending = ids(pick(handover, "pending_source_message_ids"))

    pending_line =
      if pending == "" do
        []
      else
        [
          segment(
            "The request in progress started with source message #{pending}. Read it with history.get before you continue."
          )
        ]
      end

    count = Data.integer_value(pick(handover, "user_message_count"))

    long =
      if count > @long_chat do
        [
          segment(
            "This Session is long (#{count} user messages), and most of it is no longer in front of you. " <>
              "Before you go on, read back what people said (history.list with role: \"user\", older pages with " <>
              "before_seq): their requests, decisions, and corrections from the start. Check that what you do still " <>
              "follows them."
          )
        ]
      else
        []
      end

    conversations =
      handover
      |> pick("recent_conversations")
      |> items()
      |> Enum.take(@recent_limit)
      |> Enum.flat_map(fn entry ->
        id = text_of(pick(entry, "id"))
        if id == "", do: [], else: [segment("Recent conversation to read back: #{id}.")]
      end)

    tools =
      handover
      |> pick("active_async_tools")
      |> items()
      |> Enum.flat_map(fn entry ->
        id = text_of(pick(entry, "id"))

        if id == "" do
          []
        else
          [
            segment(
              "Background tool call still running: #{text_of(pick(entry, "name"))} (#{id}). Its result arrives as a new message."
            )
          ]
        end
      end)

    wait = pick(handover, "wait")

    wait_line =
      if is_map(wait) do
        [
          segment(
            "An active wait is set (#{text_of(pick(wait, "reason"))}). Its timeout arrives as a new message."
          )
        ]
      else
        []
      end

    [head, range, guide] ++
      pending_line ++
      long ++ conversations ++ tools ++ wait_line ++ [segment("</context-handover>")]
  end

  def text(handover) do
    handover
    |> segments()
    |> Enum.map_join("\n", fn s -> text_of(Map.get(s, "content")) end)
  end

  def message(handover) do
    %{
      id: 0,
      role: "summary",
      content: text(handover),
      system_part: "handover_preamble"
    }
  end
end
