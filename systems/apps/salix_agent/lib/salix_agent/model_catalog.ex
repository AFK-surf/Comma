defmodule SalixAgent.ModelCatalog do
  @moduledoc "Model capabilities and source-specific catalog entries."

  @implicit_keepalive_prefixes ["gemini-4-"]
  @keepalive_excluded_protocols ["anthropic"]

  @tokendance_vendors %{
    "openai" => "openai",
    "anthropic" => "anthropic",
    "google" => "google",
    "qwen" => "qwen",
    "deepseek" => "deepseek",
    "minimax" => "minimax",
    "moonshotai" => "kimi",
    "moonshot ai" => "kimi",
    "z.ai" => "glm",
    "mistral" => "mistral",
    "meta" => "meta",
    "xai" => "xai"
  }

  @tokendance_protocols %{
    "openai:responses" => "responses",
    "openai:chat-completions" => "chat_completions",
    "anthropic:messages" => "anthropic"
  }

  @doc "Set a route's strict JSON schema option using the configured wire protocol."
  @spec put_strict_json_schema(map(), String.t(), map()) :: map()
  def put_strict_json_schema(%{"protocol" => "anthropic"} = opts, _name, _schema), do: opts

  def put_strict_json_schema(%{"protocol" => "responses"} = opts, name, schema) do
    Map.put(opts, "response_format", %{
      "type" => "json_schema",
      "name" => name,
      "strict" => true,
      "schema" => schema
    })
  end

  def put_strict_json_schema(opts, name, schema) do
    # Direct DeepSeek Chat uses the in-prompt schema. A proxy can accept a wire schema.
    if opts["protocol"] in [nil, "", "chat_completions"] and
         URI.parse(opts["base_url"] || "").host == "api.deepseek.com" and
         String.starts_with?(opts["model"] || "", "deepseek") do
      Map.delete(opts, "response_format")
    else
      Map.put(opts, "response_format", %{
        "type" => "json_schema",
        "json_schema" => %{"name" => name, "strict" => true, "schema" => schema}
      })
    end
  end

  @doc "Whether the model has a short-lived implicit cache that idle requests can keep warm."
  @spec implicit_prompt_cache_keepalive?(term(), term()) :: boolean()
  def implicit_prompt_cache_keepalive?(model, prefix_override) when is_binary(model) do
    name = model |> String.trim() |> String.downcase() |> String.split("/") |> List.last()

    prefixes =
      if is_list(prefix_override), do: prefix_override, else: @implicit_keepalive_prefixes

    name != "" and
      Enum.any?(prefixes, fn prefix ->
        is_binary(prefix) and prefix != "" and String.starts_with?(name, String.downcase(prefix))
      end)
  end

  def implicit_prompt_cache_keepalive?(_model, _prefix_override), do: false

  @doc "Protocols with explicit cache markers that idle requests must not rewrite."
  def prompt_cache_keepalive_excluded_protocols, do: @keepalive_excluded_protocols

  def normalize(base_url, model) do
    case source(base_url) do
      :tokendance -> model |> protocols() |> tokendance()
      :generic -> Map.delete(model, "supported_protocols")
    end
  end

  defp source(value) when is_binary(value) do
    case URI.new(String.trim(value)) do
      {:ok,
       %URI{
         scheme: "https",
         host: host,
         port: 443,
         path: path,
         userinfo: nil,
         query: nil,
         fragment: nil
       }}
      when is_binary(host) and is_binary(path) ->
        if String.downcase(host) == "tokendance.space" and
             String.trim_trailing(path, "/") == "/gateway/v1", do: :tokendance, else: :generic

      _ ->
        :generic
    end
  end

  defp source(_), do: :generic

  defp protocols(%{"supported_protocols" => declarations} = model) when is_list(declarations) do
    # Invalid or excessive declarations mean unknown, not unsupported.
    declarations = Enum.take(declarations, 33)

    if length(declarations) <= 32 and Enum.all?(declarations, &is_binary/1) do
      protocols =
        declarations
        |> Enum.map(&Map.get(@tokendance_protocols, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      Map.put(model, "supported_protocols", protocols)
    else
      Map.delete(model, "supported_protocols")
    end
  end

  defp protocols(model), do: Map.delete(model, "supported_protocols")

  defp tokendance(%{"name" => name} = model) when is_binary(name) do
    case String.split(name, ":", parts: 2) do
      [prefix, rest] ->
        vendor = Map.get(@tokendance_vendors, prefix |> String.trim() |> String.downcase())
        title = String.trim(rest)

        if vendor && title != "" && model["vendor"] in [nil, vendor] do
          model |> Map.put("name", title) |> Map.put("vendor", vendor)
        else
          model
        end

      _ ->
        model
    end
  end

  defp tokendance(model), do: model
end
