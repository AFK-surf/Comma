defmodule SalixVerifiedKernel.Provider.Error do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common

  @overflow_phrases [
    "context_length_exceeded",
    "context_window_exceeded",
    "max_context_length",
    "maximum context length",
    "prompt is too long",
    "input is too long",
    "exceed max message tokens"
  ]

  @overflow_keys [
    "error",
    "errors",
    "code",
    "type",
    "message",
    "reason",
    "details",
    "response",
    "incomplete_details"
  ]

  @thinking_sig_keys ["error", "errors", "message", "reason", "details", "response"]

  @answer_statuses [
    {"server_is_overloaded", 529},
    {"rate_limit_exceeded", 429},
    {"server_error", 500},
    {"service_unavailable_error", 503}
  ]

  def preview(v) do
    raw = if is_binary(v), do: v, else: inspect(v)

    if byte_size(raw) <= 4096 do
      raw
    else
      trim_utf8(raw, 4096)
    end
  end

  defp trim_utf8(_raw, 0), do: ""

  defp trim_utf8(raw, size) do
    slice = binary_part(raw, 0, size)
    if String.valid?(slice), do: slice, else: trim_utf8(raw, size - 1)
  end

  defp overflow_text?(text) do
    lower = String.downcase(text)

    Enum.any?(@overflow_phrases, &String.contains?(lower, &1)) or
      ((String.contains?(lower, "context window") or String.contains?(lower, "context length") or
          String.contains?(lower, "context limit") or
          String.contains?(lower, "input token count") or String.contains?(lower, "input length")) and
         (String.contains?(lower, "exceed") or String.contains?(lower, "too long") or
            String.contains?(lower, "too large")))
  end

  defp overflow_value?(0, _value), do: false

  defp overflow_value?(fuel, value) when is_binary(value) do
    case decode(value) do
      nil -> overflow_text?(value)
      decoded -> overflow_value?(fuel - 1, decoded)
    end
  end

  defp overflow_value?(fuel, value) when is_map(value) do
    Enum.any?(@overflow_keys, fn key -> overflow_value?(fuel - 1, field(value, key)) end)
  end

  defp overflow_value?(fuel, value) when is_list(value) do
    Enum.any?(value, &overflow_value?(fuel - 1, &1))
  end

  defp overflow_value?(_fuel, _value), do: false

  def overflow?(value), do: overflow_value?(8, value)

  defp thinking_signature_text?(text) do
    lower = String.downcase(text)

    String.contains?(lower, "invalid `signature` in `thinking` block") or
      String.contains?(lower, "invalid signature in thinking block") or
      String.contains?(lower, "invalid `signature` in `redacted_thinking` block") or
      String.contains?(lower, "invalid signature in redacted_thinking block") or
      (String.contains?(lower, "thinking") and String.contains?(lower, "signature") and
         String.contains?(lower, "differs from when it was created"))
  end

  defp thinking_signature_value?(0, _value), do: false

  defp thinking_signature_value?(fuel, value) when is_binary(value) do
    case decode(value) do
      nil -> thinking_signature_text?(value)
      decoded -> thinking_signature_value?(fuel - 1, decoded)
    end
  end

  defp thinking_signature_value?(fuel, value) when is_map(value) do
    Enum.any?(@thinking_sig_keys, fn key ->
      thinking_signature_value?(fuel - 1, field(value, key))
    end)
  end

  defp thinking_signature_value?(fuel, value) when is_list(value) do
    Enum.any?(value, &thinking_signature_value?(fuel - 1, &1))
  end

  defp thinking_signature_value?(_fuel, _value), do: false

  def thinking_signature_invalid?(value), do: thinking_signature_value?(8, value)

  def base(provider, category, message, retryable \\ false) do
    %{
      "type" => "llm_error",
      "provider" => provider,
      "category" => category,
      "message" => message,
      "retryable" => retryable
    }
  end

  def permanent(provider, reason) do
    message =
      if reason == "output_token_limit" do
        "LLM tool output reached the output token limit. Increase the agent template's Max tokens or reduce the requested output size before retrying."
      else
        "LLM tool arguments must be a complete JSON object; the provider returned incomplete or invalid arguments. No tools from this response were executed."
      end

    {:error, Map.put(base(provider, "permanent_provider_error", message), "reason", reason)}
  end

  def transport(provider, reason) do
    {:error,
     Map.put(
       base(provider, "transport_error", "LLM provider transport failed", true),
       "reason",
       preview(reason)
     )}
  end

  defp http_error(provider, status, body) do
    retryable = is_integer(status) and (status == 408 or status == 429 or status >= 500)
    over = status != 429 and status != 401 and status != 403 and overflow?(body)

    thinking_sig =
      provider == "anthropic" and status == 400 and not over and thinking_signature_invalid?(body)

    model_not_found =
      status == 400 and not over and not thinking_sig and model_not_found_body?(body)

    category =
      cond do
        over -> "context_overflow"
        retryable -> "retryable_provider_error"
        true -> "permanent_provider_error"
      end

    message =
      if over do
        "LLM provider rejected the request as over context"
      else
        cat(["LLM provider returned HTTP ", status])
      end

    err =
      base(provider, category, message, not over and retryable)
      |> Map.put("status", status)
      |> Map.put("body", preview(body))

    err = if thinking_sig, do: Map.put(err, "reason", "thinking_signature_invalid"), else: err
    if model_not_found, do: Map.put(err, "failure_class", "model_not_found"), else: err
  end

  defp model_not_found_body?(%{} = payload) do
    nested = payload["error"] || payload[:error]

    model_not_found_fields?(payload) or
      (is_map(nested) and model_not_found_fields?(nested))
  end

  defp model_not_found_body?(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{} = decoded} -> model_not_found_body?(decoded)
      _ -> false
    end
  end

  defp model_not_found_body?(_), do: false

  defp model_not_found_fields?(%{} = map) do
    Enum.any?(
      [
        map["failure_class"] || map[:failure_class],
        map["code"] || map[:code],
        map["type"] || map[:type]
      ],
      fn
        value when is_binary(value) ->
          value |> String.trim() |> String.downcase() == "model_not_found"

        _ ->
          false
      end
    )
  end

  def http(provider, status, body), do: {:error, http_error(provider, status, body)}

  defp answer_status(details) do
    error = if is_map(get(details, "error")), do: get(details, "error"), else: details

    Enum.find_value(@answer_statuses, fn {code, status} ->
      if get(error, "code") == code or get(error, "type") == code, do: status, else: nil
    end)
  end

  def state(provider, status, details) do
    if not member(status, ["incomplete", "failed", "cancelled", "expired"]) do
      nil
    else
      over = overflow?(details)

      case {over, status == "failed", answer_status(details)} do
        {false, true, code} when is_integer(code) ->
          body =
            try do
              encode(details)
            rescue
              ArgumentError -> details
            end

          err = http_error(provider, code, body)
          message = cat(["LLM provider response ended as ", status])

          {:error,
           err
           |> Map.put("message", message)
           |> Map.put("provider_status", status)}

        _ ->
          category = if over, do: "context_overflow", else: "permanent_provider_error"

          message =
            if over do
              "LLM provider rejected the request as over context"
            else
              cat(["LLM provider response ended as ", status])
            end

          {:error,
           base(provider, category, message)
           |> Map.put("provider_status", status)
           |> Map.put("details", preview(details))}
      end
    end
  end
end
