defmodule SalixAgent.Tools.WebSearchGrounding do
  @moduledoc false

  alias SalixAgent.{AccountPool, SubscriptionStore}

  @gateway ~r{\Ahttps://gateway\.ai\.cloudflare\.com/v1/[\w-]+/[\w-]+/google-vertex-ai/v1/projects/[\w-]+/locations/global/?\z}
  @path "/publishers/google/models/gemini-helium:generateContent"
  @timeout 15_000
  @max_bytes 512 * 1024
  @citation_host "vertexaisearch.cloud.google.com"

  def citation_host?(host) when is_binary(host) do
    name =
      host
      |> URI.decode()
      |> String.trim()
      |> String.downcase()
      |> String.replace(["。", "．", "｡"], ".")
      |> String.trim_trailing(".")

    name == @citation_host or String.ends_with?(name, "." <> @citation_host)
  end

  def citation_host?(_), do: false

  def search(query, limit, opts) do
    now = SystemsClock.monotonic_time(:millisecond)
    timeout = min(opts[:receive_timeout] || @timeout, @timeout)
    deadline = min(opts[:deadline_ms] || :infinity, now + timeout)

    if deadline <= now do
      {:error, {:grounding, :timeout}}
    else
      # Keep cancellation linked through the tool. Handle failures inside the
      # worker so the tool never traps an exit from its own caller.
      task = SystemsRuntime.Task.async(fn -> run(query, limit, opts, deadline) end)
      remaining = max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

      case SystemsClock.yield(task, remaining) do
        {:ok, result} ->
          result

        {:exit, _} ->
          {:error, {:grounding, :unavailable}}

        nil ->
          SystemsRuntime.Task.shutdown(task, :brutal_kill)
          {:error, {:grounding, :timeout}}
      end
    end
  end

  defp run(query, limit, opts, deadline) do
    with {:ok, url, key} <- endpoint() do
      remaining = deadline - SystemsClock.monotonic_time(:millisecond)

      if remaining > 0,
        do: request(url, key, body(query, limit, opts), remaining),
        else: {:error, {:grounding, :timeout}}
    end
  catch
    _, _ -> {:error, {:grounding, :unavailable}}
  end

  # Only the platform owns this credential. The router can use a different protocol.
  defp endpoint do
    tenant = AccountPool.platform_tenant()

    with {:ok, keys} <- SubscriptionStore.usable_api_keys(tenant) do
      Enum.find_value(keys, {:error, {:grounding, :not_configured}}, fn
        %{
          "source" => "cloudflare-ai-gateway",
          "auth" => "bearer",
          "endpoints" => %{"anthropic" => base}
        } = profile
        when is_binary(base) ->
          if Regex.match?(@gateway, base) do
            case SubscriptionStore.open(tenant, profile["id"], profile["credentials"]) do
              {:ok, %{"api_key" => key}} when is_binary(key) and key != "" ->
                {:ok, String.trim_trailing(base, "/") <> @path, key}

              _ ->
                {:error, {:grounding, :credentials}}
            end
          end

        _ ->
          nil
      end)
    else
      _ -> {:error, {:grounding, :profile_unavailable}}
    end
  end

  defp body(query, limit, opts) do
    operators =
      case opts[:include_domains] do
        nil -> Enum.map_join(opts[:exclude_domains] || [], " ", &("-site:" <> &1))
        domains -> "(" <> Enum.map_join(domains, " OR ", &("site:" <> &1)) <> ")"
      end

    after_date =
      case opts[:start_published_date] do
        nil ->
          nil

        date when byte_size(date) == 10 ->
          "after:" <> date

        timestamp ->
          {:ok, utc, _} = DateTime.from_iso8601(timestamp)
          "after:" <> Date.to_iso8601(DateTime.to_date(utc))
      end

    text =
      [String.trim(query), operators, after_date]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" ")

    instruction =
      "Use Google Search with the original query and its operators. Look for primary sources, independent sites, community discussions and videos. Give concise, specific findings in the query language from up to #{limit} different sites, citing each."

    %{
      systemInstruction: %{parts: [%{text: instruction}]},
      contents: [%{role: "user", parts: [%{text: text}]}],
      tools: [%{google_search: %{}}],
      generationConfig: %{thinkingConfig: %{thinkingLevel: "low"}, maxOutputTokens: 1536}
    }
  end

  defp request(url, key, body, timeout) do
    options = [
      json: body,
      headers: [{"cf-aig-authorization", "Bearer " <> key}],
      retry: false,
      redirect: false,
      decode_body: false,
      into: &collect/2,
      receive_timeout: timeout
    ]

    options =
      case SystemsRuntime.get_env(:salix_agent, :web_grounding_plug) do
        nil -> options
        plug -> Keyword.put(options, :plug, plug)
      end

    case Req.post(url, options) do
      {:ok, %{body: :too_large}} ->
        {:error, {:grounding, :response_too_large}}

      {:ok, %{status: 200, body: response}} ->
        case Jason.decode(response || "") do
          {:ok, data} -> parse(data)
          _ -> {:error, {:grounding, :invalid_response}}
        end

      {:ok, %{status: status}} ->
        {:error, {:grounding, {:http, status}}}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, {:grounding, :timeout}}

      {:error, _} ->
        {:error, {:grounding, :transport}}
    end
  end

  defp collect({:data, chunk}, {request, response}) do
    bytes = response.body || ""

    if byte_size(bytes) + byte_size(chunk) > @max_bytes do
      {:halt, {request, %{response | body: :too_large}}}
    else
      {:cont, {request, %{response | body: bytes <> chunk}}}
    end
  end

  # The support indices refer to the original chunks. Never split or reorder them.
  defp parse(%{
         "candidates" => [
           %{
             "finishReason" => "STOP",
             "content" => %{"parts" => parts},
             "groundingMetadata" =>
               %{"groundingChunks" => [%{"web" => %{"uri" => uri}} | _]} = metadata
           }
           | _
         ]
       })
       when is_list(parts) and is_binary(uri) do
    text =
      for %{"text" => value} = part <- parts,
          part["thought"] != true,
          is_binary(value),
          into: "",
          do: value

    with true <- String.trim(text) != "",
         {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
         when is_binary(host) and host != "" <- URI.new(uri) do
      {:ok,
       [
         %{
           "title" => "Google Search",
           "url" => uri,
           "text" => text,
           "groundingMetadata" => metadata
         }
       ]}
    else
      _ -> {:error, {:grounding, :invalid_response}}
    end
  end

  defp parse(_), do: {:error, {:grounding, :invalid_response}}
end
