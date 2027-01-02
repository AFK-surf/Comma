defmodule SalixVerifiedKernel.Provider.Usage do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common

  def to_int(n) when is_integer(n), do: n
  def to_int(f) when is_float(f), do: trunc(f)

  def to_int(raw) when is_binary(raw) do
    {sign, rest} =
      case raw do
        <<"-", tail::binary>> -> {-1, tail}
        <<"+", tail::binary>> -> {1, tail}
        _ -> {1, raw}
      end

    digits = take_digits(rest, [])

    case digits do
      "" -> 0
      _ -> sign * String.to_integer(digits)
    end
  end

  def to_int(_), do: 0

  defp take_digits(<<c, rest::binary>>, acc) when c >= ?0 and c <= ?9,
    do: take_digits(rest, [c | acc])

  defp take_digits(_rest, acc), do: acc |> Enum.reverse() |> List.to_string()

  defp count(v, k), do: to_int(get(v, k))
  defp detail(v, k, sub), do: get(get(v, k), sub)

  defp optional_count(nil), do: nil
  defp optional_count(n) when is_integer(n) and n >= 0, do: n
  defp optional_count(f) when is_float(f) and f >= 0, do: trunc(f)

  defp optional_count(raw) when is_binary(raw) do
    rest =
      case raw do
        <<"+", tail::binary>> -> tail
        _ -> raw
      end

    case take_digits(rest, []) do
      "" -> nil
      digits -> String.to_integer(digits)
    end
  end

  defp optional_count(_), do: nil

  defp billable_completion(prompt, raw_completion, reasoning, reported_total) do
    r = reasoning || 0
    t = to_int(reported_total)

    if r > 0 and (raw_completion < r or (t > 0 and t == prompt + raw_completion + r)) do
      raw_completion + r
    else
      raw_completion
    end
  end

  defp total(v, prompt, completion) do
    n = to_int(v)
    if n == 0, do: prompt + completion, else: n
  end

  defp summary(prompt, completion, read, write, reported_total \\ nil, reasoning \\ nil) do
    base = %{
      "prompt_tokens" => prompt,
      "completion_tokens" => completion,
      "total_tokens" => total(reported_total, prompt, completion),
      "cache_read_input_tokens" => read,
      "cache_write_input_tokens" => write
    }

    if reasoning != nil, do: Map.put(base, "reasoning_tokens", reasoning), else: base
  end

  def anthropic(v) when is_map(v) do
    cc = get(v, "cache_creation")

    write =
      if is_map(cc) do
        count(cc, "ephemeral_5m_input_tokens") + count(cc, "ephemeral_1h_input_tokens")
      else
        count(v, "cache_creation_input_tokens")
      end

    hour = if is_map(cc), do: count(cc, "ephemeral_1h_input_tokens"), else: 0
    read = count(v, "cache_read_input_tokens")

    usage =
      summary(count(v, "input_tokens") + read + write, count(v, "output_tokens"), read, write)

    if hour > 0, do: Map.put(usage, "cache_write_1h_input_tokens", hour), else: usage
  end

  def anthropic(_), do: nil

  defp top_write(v) do
    top = get(v, "cache_creation_input_tokens")

    if top != nil do
      to_int(top)
    else
      count(get(v, "cache_creation"), "ephemeral_5m_input_tokens") +
        count(get(v, "cache_creation"), "ephemeral_1h_input_tokens")
    end
  end

  def openai(v) when is_map(v) do
    top_read = count(v, "cache_read_input_tokens")
    write = top_write(v)

    prompt =
      cond do
        count(v, "prompt_tokens") > 0 ->
          count(v, "prompt_tokens")

        count(v, "input_tokens") > 0 or count(v, "uncached_input_tokens") > 0 or
          top_read > 0 or write > 0 ->
          to_int(coalesce([get(v, "input_tokens"), get(v, "uncached_input_tokens")])) +
            top_read + write

        true ->
          0
      end

    read =
      if get(v, "cache_read_input_tokens") == nil do
        to_int(
          coalesce([
            detail(v, "prompt_tokens_details", "cached_tokens"),
            detail(v, "input_tokens_details", "cached_tokens")
          ])
        )
      else
        top_read
      end

    write =
      if write == 0 do
        to_int(
          coalesce([
            detail(v, "prompt_tokens_details", "cache_write_tokens"),
            detail(v, "input_tokens_details", "cache_write_tokens")
          ])
        )
      else
        write
      end

    raw_completion = to_int(coalesce([get(v, "completion_tokens"), get(v, "output_tokens")]))

    reasoning =
      optional_count(
        coalesce([
          detail(v, "completion_tokens_details", "reasoning_tokens"),
          detail(v, "output_tokens_details", "reasoning_tokens"),
          get(v, "reasoning_tokens")
        ])
      )

    reported_total = get(v, "total_tokens")
    completion = billable_completion(prompt, raw_completion, reasoning, reported_total)

    summary(
      prompt,
      completion,
      read,
      write,
      reported_total,
      reasoning
    )
  end

  def openai(_), do: nil

  defp gemini(v) when is_map(v) do
    prompt = to_int(coalesce([get(v, "promptTokenCount"), get(v, "prompt_token_count")]))

    candidates =
      to_int(coalesce([get(v, "candidatesTokenCount"), get(v, "candidates_token_count")]))

    reasoning =
      optional_count(coalesce([get(v, "thoughtsTokenCount"), get(v, "thoughts_token_count")]))

    completion = candidates + (reasoning || 0)

    tot =
      total(
        coalesce([get(v, "totalTokenCount"), get(v, "total_token_count")]),
        prompt,
        completion
      )

    read =
      to_int(coalesce([get(v, "cachedContentTokenCount"), get(v, "cached_content_token_count")]))

    if prompt == 0 and completion == 0 and tot == 0 and read == 0 and reasoning == nil do
      nil
    else
      summary(prompt, completion, read, 0, tot, reasoning)
    end
  end

  defp gemini(_), do: nil

  defp merge_missing(nil, y), do: y
  defp merge_missing(x, nil), do: x

  defp merge_missing(x, y) when is_map(y) do
    had_completion? = to_int(Map.get(x, "completion_tokens")) > 0
    had_reasoning? = Map.get(x, "reasoning_tokens") != nil

    merged =
      Enum.reduce(y, x, fn {k, v}, acc ->
        cond do
          k == "reasoning_tokens" ->
            if Map.get(acc, k) == nil, do: Map.put(acc, k, v), else: acc

          to_int(Map.get(acc, k)) == 0 ->
            Map.put(acc, k, v)

          true ->
            acc
        end
      end)

    if had_completion? and not had_reasoning? and is_integer(Map.get(merged, "reasoning_tokens")) do
      prompt = to_int(Map.get(merged, "prompt_tokens"))
      raw_completion = to_int(Map.get(merged, "completion_tokens"))
      reasoning = Map.get(merged, "reasoning_tokens")
      reported_total = Map.get(merged, "total_tokens")
      completion = billable_completion(prompt, raw_completion, reasoning, reported_total)

      merged
      |> Map.put("completion_tokens", completion)
      |> Map.put("total_tokens", total(reported_total, prompt, completion))
    else
      merged
    end
  end

  def chat(resp) do
    openai(get(resp, "usage"))
    |> merge_missing(gemini(coalesce([get(resp, "usageMetadata"), get(resp, "usage_metadata")])))
    |> merge_missing(
      gemini(
        coalesce([
          detail(resp, "usage", "usageMetadata"),
          detail(resp, "usage", "usage_metadata")
        ])
      )
    )
  end

  def responses(v) when is_map(v) do
    prompt =
      count(v, "input_tokens") + count(v, "cache_read_input_tokens") +
        count(v, "cache_creation_input_tokens")

    read =
      if get(v, "cache_read_input_tokens") == nil do
        to_int(detail(v, "input_tokens_details", "cached_tokens"))
      else
        count(v, "cache_read_input_tokens")
      end

    write =
      if get(v, "cache_creation_input_tokens") == nil do
        to_int(detail(v, "input_tokens_details", "cache_write_tokens"))
      else
        count(v, "cache_creation_input_tokens")
      end

    reasoning = optional_count(detail(v, "output_tokens_details", "reasoning_tokens"))
    reported_total = get(v, "total_tokens")
    completion = billable_completion(prompt, count(v, "output_tokens"), reasoning, reported_total)

    merge_maps(
      summary(prompt, completion, read, write, reported_total),
      %{
        "usage_reported" => true,
        "prompt_tokens_reported" => is_number(get(v, "input_tokens")),
        "completion_tokens_reported" => is_number(get(v, "output_tokens")),
        "cache_read_tokens_reported" =>
          is_number(
            coalesce([
              get(v, "cache_read_input_tokens"),
              detail(v, "input_tokens_details", "cached_tokens")
            ])
          ),
        "reasoning_tokens" => reasoning
      }
    )
  end

  def responses(_), do: nil

  def attach(result, nil, _model, _transformations), do: result

  def attach(result, usage, model, transformations) do
    metadata = put_optional(%{"usage" => usage}, "model", model)

    metadata =
      if is_list(transformations) do
        Map.put(metadata, "input_transformations", transformations)
      else
        metadata
      end

    attach_trace(result, metadata)
  end

  def attach(result, usage, model), do: attach(result, usage, model, nil)
end
