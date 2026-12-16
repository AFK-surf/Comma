defmodule SalixAgent.SessionHistory.Document do
  @moduledoc "Original-history text selection and identical hot/cold normalization."
  alias SalixAgent.SessionHistory.Episodes
  @excluded ~w(history.search history.list history.get)
  @chunk_size 8192
  @overlap 127

  def excluded_tools, do: @excluded

  def fold(text),
    do: text |> String.normalize(:nfkc) |> String.downcase() |> String.normalize(:nfkc)

  @doc "Whether a stored message or record is an Agent-private Standing Memory runtime block (G3)."
  def private_standing_memory?(%{kind: "message", data: data}) when is_map(data),
    do: private_standing_memory?(data)

  def private_standing_memory?(%{"runtime_message_type" => "private_standing_memory"}), do: true
  def private_standing_memory?(%{"type" => "private_standing_memory"}), do: true

  def private_standing_memory?(%{
        "do_not_send_to_llm" => %{"runtime_message_type" => "private_standing_memory"}
      }),
      do: true

  def private_standing_memory?(_), do: false

  def text(%{kind: "message", data: data}) do
    cond do
      private_standing_memory?(data) ->
        ""

      data["role"] == "tool" and excluded?(data) ->
        ""

      true ->
        calls = Enum.reject(data["tool_calls"] || [], &excluded?/1)

        [plain(data["content"]), if(calls == [], do: "", else: Jason.encode!(calls))]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")
    end
  end

  def text(%{kind: kind, data: data}) when kind in ["tool_result", "async_result"] do
    if excluded?(data),
      do: "",
      else: plain(data["result_json"] || data["result"] || data["output"])
  end

  def text(%{kind: "fact"} = record), do: Episodes.text(record) || ""
  def text(_), do: ""

  def documents(record) do
    record
    |> text()
    |> normalize()
    |> String.codepoints()
    |> Enum.chunk_every(@chunk_size, @chunk_size - @overlap)
    |> Enum.with_index()
    |> Enum.map(fn {points, part} -> document(record, part, Enum.join(points)) end)
  end

  @doc """
  Part 0 of documents/1 without chunking the rest of a large record. Its text
  folds a bounded prefix of the original text.
  """
  def first_document(record) do
    case record |> text() |> String.slice(0, @chunk_size) |> normalize() do
      "" -> []
      text -> [document(record, 0, String.slice(text, 0, @chunk_size))]
    end
  end

  defp normalize(text), do: text |> String.replace(<<0>>, "�") |> fold()

  defp document(record, part, text) do
    %{
      "seq" => record.seq,
      "part" => part,
      "text" => text,
      "kind" => record.kind,
      "tool_name" => tool_name(record),
      # The index keeps a `label` column that nothing reads any more.
      "label" => []
    }
  end

  defp tool_name(%{kind: "fact", data: data}), do: data["kind"] || ""
  defp tool_name(%{data: data}), do: data["tool_name"] || data["name"] || ""

  defp excluded?(data) when is_map(data),
    do: (data["tool_name"] || data["name"] || get_in(data, ["function", "name"])) in @excluded

  defp excluded?(_), do: false
  defp plain(nil), do: ""
  defp plain(text) when is_binary(text), do: text
  defp plain(blocks) when is_list(blocks), do: Enum.map_join(blocks, "\n", &block_text/1)
  defp plain(value), do: Jason.encode!(value)
  defp block_text(%{"type" => type}) when type in ["image", "image_url", "audio", "video"], do: ""
  defp block_text(%{"text" => text}) when is_binary(text), do: text
  defp block_text(value), do: plain(value)
end
