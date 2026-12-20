defmodule SalixVerifiedKernel.Session.RequestPage do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Attachments, Data}

  @page_key "result_page"
  @escape_mark "\\u"
  @max_bytes 120_000

  defp resized(message, envelope, page, text, chars) do
    content = text |> String.graphemes() |> Enum.take(chars) |> IO.iodata_to_binary()
    offset = Data.integer_value(Attachments.get(page, "offset"))
    total = Data.integer_value(Attachments.get(page, "total_chars"))
    next = offset + String.length(content)

    page =
      page
      |> Map.put("content", content)
      |> Map.put("content_chars", chars)
      |> Map.put("truncated", offset > 0 or next < total)

    page =
      if next < total,
        do: Map.put(page, "next_offset", next),
        else: Map.delete(page, "next_offset")

    Attachments.put_field(
      message,
      "content",
      Attachments.encode(Map.put(envelope, "result_page", page))
    )
  end

  def fit(annotate, message) when is_function(annotate, 1) do
    if Attachments.field(message, "role") != "runtime" do
      message
    else
      raw = Attachments.field(message, "content")

      if is_binary(raw) and not Data.contains_bytes?(raw, @page_key) and
           not Data.contains_bytes?(raw, @escape_mark) do
        message
      else
        case Attachments.decode(raw) do
          envelope when is_map(envelope) ->
            fit_envelope(annotate, message, envelope)

          _ ->
            message
        end
      end
    end
  end

  defp fit_envelope(annotate, message, envelope) do
    page = Attachments.get(envelope, "result_page")

    if Attachments.get(envelope, "tool_name") != "tool_call.get_result" or not is_map(page) do
      message
    else
      content = Attachments.get(page, "content")
      offset = Attachments.get(page, "offset")
      total = Attachments.get(page, "total_chars")

      if not is_binary(content) or not String.valid?(content) or not is_integer(offset) or
           offset < 0 or not is_integer(total) or total < 0 do
        message
      else
        maximum = String.length(content)
        remaining = max(0, total - offset)
        minimum = if remaining > 0, do: 1, else: 0

        if maximum < minimum or maximum > remaining do
          message
        else
          fits = fn candidate ->
            projected = annotate.(Attachments.drop_field(candidate, "result_seq"))
            byte_size(Attachments.encode([projected])) <= @max_bytes
          end

          cond do
            fits.(message) ->
              message

            not fits.(resized(message, envelope, page, content, minimum)) ->
              message

            true ->
              best = binary_search(minimum, maximum, fits, message, envelope, page, content)
              resized(message, envelope, page, content, best)
          end
        end
      end
    end
  end

  defp binary_search(low, high, _fits, _message, _envelope, _page, _content) when low >= high,
    do: low

  defp binary_search(low, high, fits, message, envelope, page, content) do
    mid = div(low + high + 1, 2)

    if fits.(resized(message, envelope, page, content, mid)) do
      binary_search(mid, high, fits, message, envelope, page, content)
    else
      binary_search(low, mid - 1, fits, message, envelope, page, content)
    end
  end
end
