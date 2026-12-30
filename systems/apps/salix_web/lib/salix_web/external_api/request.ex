defmodule SalixWeb.ExternalAPI.Request do
  @moduledoc """
  What the external model API (docs/architecture/external-api.md) accepts, for each wire
  protocol.

  The gateway sends a request on the platform's credential, and the meter
  prices tokens only. So each protocol has a list of fields: a field outside
  it is refused, and so is a tool that the provider runs and bills by itself,
  a paid service tier, or state that the provider would keep between requests.
  """

  alias SalixWeb.StationLLM

  @enforce_keys [:protocol, :model, :body, :stream?, :include_usage?, :max_tokens]
  defstruct @enforce_keys

  @type protocol :: String.t()
  @type t :: %__MODULE__{
          protocol: protocol(),
          model: String.t(),
          body: map(),
          stream?: boolean(),
          include_usage?: boolean(),
          max_tokens: pos_integer() | nil
        }
  @type error :: {:error, {:invalid, code :: String.t(), message :: String.t()}}

  @fields %{
    "chat_completions" =>
      ~w(model messages max_tokens max_completion_tokens temperature top_p stop stream
         stream_options tools tool_choice parallel_tool_calls response_format seed
         frequency_penalty presence_penalty logit_bias logprobs top_logprobs reasoning_effort
         thinking verbosity prompt_cache_key),
    "anthropic" =>
      ~w(model messages max_tokens system temperature top_p top_k stop_sequences stream tools
         tool_choice thinking output_config context_management cache_control),
    "responses" =>
      ~w(model input instructions max_output_tokens temperature top_p stream stream_options tools
         tool_choice parallel_tool_calls reasoning text include truncation top_logprobs
         prompt_cache_key)
  }

  # Fields that only describe the caller. They are accepted and not sent on.
  @ignored ~w(user metadata safety_identifier client_metadata)

  # Values that ask for what the gateway does anyway.
  @defaults %{
    "service_tier" => ["auto", "default", "standard", "standard_only"],
    "store" => [false],
    "background" => [false],
    "n" => [1]
  }

  @max_tokens_fields %{
    "chat_completions" => ["max_completion_tokens", "max_tokens"],
    "anthropic" => ["max_tokens"],
    "responses" => ["max_output_tokens"]
  }

  @anthropic_client_tool ~r/\A(bash|text_editor|computer|memory)_\d{8}\z/
  @chat_content ~w(text image_url refusal)
  @text_fields ~w(model messages max_tokens max_completion_tokens temperature top_p stream
                  stream_options)
  @text_roles ~w(system developer user assistant)

  @spec parse(protocol(), term()) :: {:ok, t()} | error()
  def parse(protocol, %{} = body) when is_map_key(@fields, protocol) do
    body = Map.reject(body, fn {key, value} -> is_nil(value) or key in @ignored end)

    with {:ok, body} <- drop_defaults(body),
         :ok <- known_fields(protocol, body),
         {:ok, model} <- model(body),
         {:ok, stream?} <- stream(body),
         {:ok, max_tokens} <- max_tokens(protocol, body),
         :ok <- content(protocol, body),
         :ok <- tools(protocol, body),
         :ok <- context_management(body) do
      {:ok,
       %__MODULE__{
         protocol: protocol,
         model: model,
         body: body,
         stream?: stream?,
         include_usage?: match?(%{"include_usage" => true}, body["stream_options"]),
         max_tokens: max_tokens
       }}
    end
  end

  def parse(_protocol, _body), do: invalid("invalid_body", "a JSON object is required")

  @doc "Whether `name` is a field that a request of this protocol may have."
  @spec field?(protocol(), term()) :: boolean()
  def field?(protocol, name), do: name in @fields[protocol]

  @doc """
  The request as the text-only form that `SalixLlm.SiteProxy` translates to
  another wire protocol. It is refused when it uses more than text, because
  the translation would drop the rest. The provider must not keep the answer.
  """
  @spec text_only(t()) :: {:ok, map()} | error()
  def text_only(%__MODULE__{protocol: "chat_completions", body: body} = request) do
    extra = body |> Map.keys() |> Enum.reject(&(&1 in @text_fields)) |> Enum.sort()

    cond do
      extra != [] ->
        invalid(
          "unsupported_parameter",
          "this model accepts only text on /v1/chat/completions; not supported: " <>
            Enum.join(extra, ", ")
        )

      not Enum.all?(body["messages"], &text_message?/1) ->
        invalid(
          "unsupported_content",
          "this model accepts only text messages on /v1/chat/completions"
        )

      true ->
        {:ok,
         %{
           messages: Enum.map(body["messages"], &system_role/1),
           max_tokens: request.max_tokens,
           temperature: body["temperature"],
           top_p: body["top_p"],
           store: false
         }}
    end
  end

  @doc """
  About how many input tokens the body holds, for the credit estimate: four
  bytes of text a token. Inline file data is not text.
  """
  @spec estimated_input_tokens(t()) :: non_neg_integer()
  def estimated_input_tokens(%__MODULE__{body: body}), do: div(text_bytes(body), 4)

  # ---- internal ----

  defp drop_defaults(body) do
    Enum.reduce_while(@defaults, {:ok, body}, fn {field, accepted}, {:ok, body} ->
      case Map.pop(body, field) do
        {nil, _body} ->
          {:cont, {:ok, body}}

        {value, rest} ->
          if value in accepted,
            do: {:cont, {:ok, rest}},
            else: {:halt, invalid("unsupported_parameter", "this #{field} is not supported")}
      end
    end)
  end

  defp known_fields(protocol, body) do
    case body |> Map.keys() |> Enum.reject(&(&1 in @fields[protocol])) |> Enum.sort() do
      [] -> :ok
      extra -> invalid("unsupported_parameter", "not supported: " <> names(extra))
    end
  end

  defp model(%{"model" => model}) when is_binary(model) and byte_size(model) in 1..200,
    do: {:ok, model}

  defp model(_body), do: invalid("invalid_model", "model is required")

  defp stream(body) do
    case Map.get(body, "stream", false) do
      stream? when is_boolean(stream?) -> {:ok, stream?}
      _ -> invalid("invalid_parameter", "stream must be a boolean")
    end
  end

  defp max_tokens(protocol, body) do
    case for(field <- @max_tokens_fields[protocol], value = body[field], do: {field, value}) do
      [] when protocol == "anthropic" ->
        invalid("invalid_parameter", "max_tokens is required")

      [] ->
        {:ok, nil}

      [{_field, value} | _] when is_integer(value) and value > 0 ->
        {:ok, value}

      [{field, _value} | _] ->
        invalid("invalid_parameter", "#{field} must be a positive integer")
    end
  end

  # An audio or file part of a chat message is priced, or parsed for a fee,
  # apart from text and image tokens.
  defp content("chat_completions", %{"messages" => [_ | _] = messages}) do
    parts =
      for %{"content" => parts} when is_list(parts) <- messages, part <- parts, do: part

    cond do
      not Enum.all?(messages, &is_map/1) ->
        invalid("invalid_parameter", "each message must be an object")

      Enum.all?(parts, &match?(%{"type" => type} when type in @chat_content, &1)) ->
        :ok

      true ->
        invalid("unsupported_content", "a message part must be text or image_url")
    end
  end

  defp content("anthropic", %{"messages" => [_ | _]}), do: :ok

  defp content("responses", %{"input" => input}) when is_binary(input) or is_list(input),
    do: :ok

  defp content("responses", _body), do: invalid("invalid_parameter", "input is required")
  defp content(_protocol, _body), do: invalid("invalid_parameter", "messages is required")

  defp tools(protocol, %{"tools" => tools}) when is_list(tools) do
    if Enum.all?(tools, &client_tool?(protocol, &1)),
      do: :ok,
      else: invalid("unsupported_tool", "only tools that the client runs are supported")
  end

  defp tools(_protocol, %{"tools" => _}),
    do: invalid("invalid_parameter", "tools must be a list")

  defp tools(_protocol, _body), do: :ok

  defp client_tool?("responses", tool), do: StationLLM.client_tool?(tool)
  defp client_tool?("chat_completions", %{"type" => type}), do: type in ~w(function custom)
  defp client_tool?("anthropic", %{"type" => "custom"}), do: true

  defp client_tool?("anthropic", %{"type" => type}) when is_binary(type),
    do: type =~ @anthropic_client_tool

  defp client_tool?("anthropic", %{"name" => _} = tool), do: not is_map_key(tool, "type")
  defp client_tool?(_protocol, _tool), do: false

  # Clearing old content is free. Other edits run the model again.
  defp context_management(%{"context_management" => management}) do
    with %{"edits" => edits} when is_list(edits) <- management,
         true <- Enum.all?(edits, &match?(%{"type" => "clear_" <> _}, &1)) do
      :ok
    else
      _ -> invalid("unsupported_parameter", "only clear_* context edits are supported")
    end
  end

  defp context_management(_body), do: :ok

  defp text_message?(%{"role" => role, "content" => content} = message)
       when role in @text_roles and not is_map_key(message, "tool_calls") do
    is_binary(content) or
      (is_list(content) and
         Enum.all?(content, &match?(%{"type" => "text", "text" => text} when is_binary(text), &1)))
  end

  defp text_message?(_message), do: false

  defp system_role(%{"role" => "developer"} = message), do: %{message | "role" => "system"}
  defp system_role(message), do: message

  defp text_bytes("data:" <> _), do: 0
  defp text_bytes(text) when is_binary(text), do: byte_size(text)
  defp text_bytes(list) when is_list(list), do: list |> Enum.map(&text_bytes/1) |> Enum.sum()

  defp text_bytes(%{} = map) do
    Enum.reduce(map, 0, fn
      {key, _value}, sum when key in ["data", "file_data"] -> sum
      {key, value}, sum -> sum + byte_size(key) + text_bytes(value)
    end)
  end

  defp text_bytes(_value), do: 0

  # A field name is the caller's own text: a few, and short.
  defp names(fields),
    do: fields |> Enum.take(5) |> Enum.map_join(", ", &String.slice(&1, 0, 64))

  defp invalid(code, message), do: {:error, {:invalid, code, message}}
end
