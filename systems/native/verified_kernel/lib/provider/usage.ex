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

  defp total(v, prompt, completion) do
    n = to_int(v)
    if n == 0, do: prompt + completion, else: n
  end

  defp summary(prompt, completion, read, write, reported_total \\ nil) do
    %{
      "prompt_tokens" => prompt,
      "completion_tokens" => completion,
      "total_tokens" => total(reported_total, prompt, completion),
      "cache_read_input_tokens" => read,
      "cache_write_input_tokens" => write
    }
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

        count(v, "input_tokens") > 0 or count(v, "uncached_input_tokens") > 0 ->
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

    summary(
      prompt,
      to_int(coalesce([get(v, "completion_tokens"), get(v, "output_tokens")])),
      read,
      write,
      get(v, "total_tokens")
    )
  end

  def openai(_), do: nil

  defp gemini(v) when is_map(v) do
    prompt = to_int(coalesce([get(v, "promptTokenCount"), get(v, "prompt_token_count")]))

    completion =
      to_int(coalesce([get(v, "candidatesTokenCount"), get(v, "candidates_token_count")]))

    tot =
      total(
        coalesce([get(v, "totalTokenCount"), get(v, "total_token_count")]),
        prompt,
        completion
      )

    read =
      to_int(coalesce([get(v, "cachedContentTokenCount"), get(v, "cached_content_token_count")]))

    if prompt == 0 and completion == 0 and tot == 0 and read == 0 do
      nil
    else
      summary(prompt, completion, read, 0, tot)
    end
  end

  defp gemini(_), do: nil

  defp merge_missing(nil, y), do: y
  defp merge_missing(x, nil), do: x

  defp merge_missing(x, y) when is_map(y) do
    Enum.reduce(y, x, fn {k, v}, acc ->
      if to_int(Map.get(acc, k)) == 0, do: Map.put(acc, k, v), else: acc
    end)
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

    reasoning =
      case detail(v, "output_tokens_details", "reasoning_tokens") do
        n when is_integer(n) and n >= 0 -> n
        _ -> nil
      end

    merge_maps(
      summary(prompt, count(v, "output_tokens"), read, write, get(v, "total_tokens")),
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
