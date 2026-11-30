defmodule CommaWeb.ProactiveMailBounds do
  @moduledoc """
  UTF-8-safe body and thread size bounding for full Gmail and Outlook mail
  reads (`ProactiveMailSource`, `ProactiveOutlookMailSource`).
  """

  @min_trimmed_body_bytes 256

  @doc """
  Truncates `text` to a valid UTF-8 prefix of at most `max_bytes` bytes.
  Returns `{kept, truncated?}`.
  """
  @spec truncate_body(String.t(), non_neg_integer()) :: {String.t(), boolean()}
  def truncate_body(text, max_bytes) when is_binary(text) and is_integer(max_bytes) do
    kept = prefix_bytes(text, max_bytes)
    {kept, kept != text}
  end

  @doc """
  Fits chronologically sorted normalized messages into `max_thread_bytes` JSON
  bytes while always retaining the target `target_id` message and packing the
  newest surrounding messages first. Returns `{:ok, kept, thread_complete}` or
  `{:error, reason}` when even the target message cannot fit.
  """
  @spec fit_thread([map()], String.t(), pos_integer(), boolean()) ::
          {:ok, [map()], boolean()} | {:error, atom()}
  def fit_thread(messages, target_id, max_thread_bytes, messages_omitted? \\ false)
      when is_list(messages) and is_binary(target_id) and is_integer(max_thread_bytes) do
    indexed =
      messages
      |> Enum.with_index()
      |> Enum.sort_by(fn {msg, idx} -> {msg["sent_at_ms"] || 0, idx} end)

    sorted = Enum.map(indexed, &elem(&1, 0))

    if byte_size(Jason.encode!(sorted)) <= max_thread_bytes do
      any_truncated? = Enum.any?(sorted, &(&1["truncated"] == true))
      {:ok, sorted, not messages_omitted? and not any_truncated?}
    else
      with {target_entry, others} <- extract_target(indexed, target_id),
           {:ok, fitted_target} <- fit_target(target_entry, max_thread_bytes) do
        kept =
          others
          |> Enum.reverse()
          |> Enum.reduce([fitted_target], fn entry, acc ->
            case try_add_message(acc, entry, max_thread_bytes) do
              {:ok, updated} -> updated
              :skip -> acc
            end
          end)
          |> Enum.sort_by(fn {msg, idx} -> {msg["sent_at_ms"] || 0, idx} end)
          |> Enum.map(&elem(&1, 0))

        any_truncated? = Enum.any?(kept, &(&1["truncated"] == true))

        complete? =
          not messages_omitted? and length(kept) == length(sorted) and not any_truncated?

        {:ok, kept, complete?}
      end
    end
  end

  defp extract_target(indexed, target_id) do
    case Enum.split_with(indexed, fn {msg, _idx} -> msg["message_id"] == target_id end) do
      {[target | extra_targets], others} -> {target, extra_targets ++ others}
      {[], _others} -> {:error, :mail_thread_incomplete_or_too_large}
    end
  end

  defp fit_target({msg, idx}, max_thread_bytes) do
    if byte_size(Jason.encode!([msg])) <= max_thread_bytes do
      {:ok, {msg, idx}}
    else
      body = msg["body"] || ""
      base = msg |> Map.put("body", "") |> Map.put("truncated", true)
      empty_bytes = byte_size(Jason.encode!([base]))
      room = max_thread_bytes - empty_bytes

      cond do
        room < 0 ->
          {:error, :mail_thread_incomplete_or_too_large}

        body == "" ->
          {:error, :mail_thread_incomplete_or_too_large}

        true ->
          trimmed =
            fit_body_binary_search(body, min(byte_size(body), room), fn text ->
              byte_size(Jason.encode!([Map.put(base, "body", text)])) <= max_thread_bytes
            end)

          if trimmed == "" and List.wrap(msg["attachments"]) == [] do
            {:error, :mail_body_unavailable_or_too_large}
          else
            {:ok, {Map.put(base, "body", trimmed), idx}}
          end
      end
    end
  end

  defp try_add_message(acc, {msg, idx}, max_thread_bytes) do
    verbatim = sorted_messages([{msg, idx} | acc])

    if byte_size(Jason.encode!(verbatim)) <= max_thread_bytes do
      {:ok, [{msg, idx} | acc]}
    else
      body = msg["body"] || ""
      base = msg |> Map.put("body", "") |> Map.put("truncated", true)
      empty_bytes = byte_size(Jason.encode!(sorted_messages([{base, idx} | acc])))
      room = max_thread_bytes - empty_bytes

      if body != "" and room >= @min_trimmed_body_bytes do
        trimmed =
          fit_body_binary_search(body, min(byte_size(body), room), fn text ->
            byte_size(Jason.encode!(sorted_messages([{Map.put(base, "body", text), idx} | acc]))) <=
              max_thread_bytes
          end)

        if byte_size(trimmed) >= @min_trimmed_body_bytes do
          {:ok, [{Map.put(base, "body", trimmed), idx} | acc]}
        else
          :skip
        end
      else
        :skip
      end
    end
  end

  defp sorted_messages(entries) do
    entries
    |> Enum.sort_by(fn {msg, idx} -> {msg["sent_at_ms"] || 0, idx} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp fit_body_binary_search(body, max_raw_bytes, fits_fun) do
    do_binary_search(body, 0, max(max_raw_bytes, 0), "", fits_fun)
  end

  defp do_binary_search(_body, lo, hi, best, _fits_fun) when lo > hi, do: best

  defp do_binary_search(body, lo, hi, best, fits_fun) do
    mid = div(lo + hi, 2)
    candidate = prefix_bytes(body, mid)

    if fits_fun.(candidate) do
      do_binary_search(body, mid + 1, hi, candidate, fits_fun)
    else
      do_binary_search(body, lo, mid - 1, best, fits_fun)
    end
  end

  defp prefix_bytes(_text, limit) when limit <= 0, do: ""
  defp prefix_bytes(text, limit) when byte_size(text) <= limit, do: text

  defp prefix_bytes(text, limit) do
    trim_utf8(binary_part(text, 0, limit))
  end

  defp trim_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      trim_utf8(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end
end
