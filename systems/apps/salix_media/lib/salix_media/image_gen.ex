defmodule SalixMedia.ImageGen do
  @moduledoc """
  Image generation/editing client with Willow-compatible provider dispatch.

  Supported template `image_config.provider` values:
  `openai` (`/images/generations`) and `gemini`
  (`/models/:model:generateContent`). A missing provider keeps the older Salix
  mock endpoint (`/v1/images/generations`) for tests and local demos.
  """

  @behaviour SalixMedia

  alias SalixMedia.HTTP

  @image_option_keys [:size, :quality, :format, :background, :input_fidelity, :aspect_ratio]

  @doc """
  Returns whether an OpenAI image model accepts the `input_fidelity` parameter.

  Safe-by-default: only `gpt-image-1`, `gpt-image-1.5`, and their dated variants
  (excluding `gpt-image-1-mini*`) return `true`. `gpt-image-2`, `dall-e-*`, and
  unknown or future models return `false`.
  """
  @spec supports_input_fidelity?(term()) :: boolean()
  def supports_input_fidelity?(model) when is_binary(model) do
    normalized = model |> String.trim() |> String.downcase()

    cond do
      normalized in ["gpt-image-1", "gpt-image-1.5"] ->
        true

      String.starts_with?(normalized, "gpt-image-1-mini") ->
        false

      String.starts_with?(normalized, "gpt-image-1-") ->
        true

      String.starts_with?(normalized, "gpt-image-1.5-") ->
        true

      true ->
        false
    end
  end

  def supports_input_fidelity?(_), do: false

  @doc """
  Returns whether an OpenAI image model belongs to the `gpt-image-*` family
  (which supports `output_format` and `background`).
  """
  @spec gpt_image_model?(term()) :: boolean()
  def gpt_image_model?(model) when is_binary(model) do
    model |> String.trim() |> String.downcase() |> String.starts_with?("gpt-image-")
  end

  def gpt_image_model?(_), do: false

  @doc """
  Filters OpenAI image options against the target model's supported parameters.
  """
  @spec sanitize_openai_opts(term(), keyword()) :: keyword()
  def sanitize_openai_opts(model, opts) when is_list(opts) do
    opts =
      if supports_input_fidelity?(model),
        do: opts,
        else: Keyword.delete(opts, :input_fidelity)

    if gpt_image_model?(model),
      do: opts,
      else: Keyword.drop(opts, [:format, :background])
  end

  @doc """
  Returns the effective image options map for logging and archiving, applying
  the same OpenAI model capability filter used on the wire.
  """
  @spec effective_image_options(term(), term(), keyword()) :: map()
  def effective_image_options(provider, model, opts) when is_list(opts) do
    opts =
      case normalize_provider(provider) do
        "openai" -> sanitize_openai_opts(model, opts)
        _ -> opts
      end

    opts
    |> Keyword.take(@image_option_keys)
    |> Map.new()
  end

  @impl true
  def generate(prompt, opts \\ []) do
    provider = HTTP.provider_config(opts)

    if match?(%{"provider_config" => %{"account_pool" => _}}, opts[:config]) and
         not is_function(opts[:transport], 2) do
      {:error, :subscription_transport_required}
    else
      dispatch(prompt, opts, provider)
    end
  end

  defp dispatch(prompt, opts, provider) do
    case normalize_provider(provider.provider) do
      "openai" ->
        openai(prompt, opts, provider)

      "gemini" ->
        gemini(prompt, opts, provider)

      _ when provider.credential_scope == "tenant" ->
        {:error, :unsupported_private_media_provider}

      _ ->
        legacy(prompt, opts)
    end
  end

  defp legacy(prompt, opts) do
    if Keyword.get(opts, :input_images, []) != [] do
      {:error, :image_edit_unsupported}
    else
      body =
        %{"prompt" => prompt, "n" => Keyword.get(opts, :n, 1)}
        |> put_if("size", Keyword.get(opts, :size))
        |> put_if("model", Keyword.get(opts, :model))

      with {:ok, resp} <- HTTP.post("/v1/images/generations", body) do
        parse_openai(resp, Keyword.get(opts, :format, "png"))
      end
    end
  end

  defp openai(prompt, opts, provider) do
    sanitized = sanitize_openai_opts(provider.model, opts)
    input_images = Keyword.get(opts, :input_images, [])
    base_url = String.trim_trailing(provider.base_url, "/")
    http_opts = Keyword.take(opts, [:retry, :redirect, :receive_timeout, :max_response_bytes])

    response =
      cond do
        input_images != [] and is_function(opts[:transport], 2) ->
          images =
            Enum.map(input_images, fn img ->
              mime = img[:mime_type] || img["mime_type"] || "image/png"
              data = img[:data] || img["data"] || <<>>
              %{"image_url" => "data:" <> mime <> ";base64," <> Base.encode64(data)}
            end)

          body =
            %{"model" => provider.model, "prompt" => prompt, "n" => 1, "images" => images}
            |> put_if("size", Keyword.get(sanitized, :size))
            |> put_if("quality", Keyword.get(sanitized, :quality))
            |> put_if("output_format", normalize_format(Keyword.get(sanitized, :format)))
            |> put_if("background", Keyword.get(sanitized, :background))
            |> put_if("input_fidelity", Keyword.get(sanitized, :input_fidelity))

          HTTP.post(
            base_url <> "/images/edits",
            body,
            [provider: provider, auth: :bearer, transport: opts[:transport]] ++ http_opts
          )

        input_images != [] ->
          parts = build_openai_edit_multipart(prompt, sanitized, provider, input_images)

          HTTP.post_multipart(
            base_url <> "/images/edits",
            parts,
            [provider: provider, auth: :bearer] ++ http_opts
          )

        true ->
          body =
            %{"model" => provider.model, "prompt" => prompt, "n" => 1}
            |> put_if("size", Keyword.get(sanitized, :size))
            |> put_if("quality", Keyword.get(sanitized, :quality))
            |> put_if("output_format", normalize_format(Keyword.get(sanitized, :format)))
            |> put_if("background", Keyword.get(sanitized, :background))

          HTTP.post(
            base_url <> "/images/generations",
            body,
            [provider: provider, auth: :bearer, transport: opts[:transport]] ++ http_opts
          )
      end

    with {:ok, resp} <- response do
      format = if is_map(resp), do: resp["output_format"], else: nil
      parse_openai(resp, format || Keyword.get(opts, :format, "jpeg"))
    end
  end

  defp build_openai_edit_multipart(prompt, opts, provider, input_images) do
    text_parts =
      []
      |> append_part_if("model", provider.model)
      |> append_part_if("prompt", prompt)
      |> append_part_if("n", "1")
      |> append_part_if("size", Keyword.get(opts, :size))
      |> append_part_if("quality", Keyword.get(opts, :quality))
      |> append_part_if("output_format", normalize_format(Keyword.get(opts, :format)))
      |> append_part_if("background", Keyword.get(opts, :background))
      |> append_part_if("input_fidelity", Keyword.get(opts, :input_fidelity))

    field_name = if length(input_images) == 1, do: "image", else: "image[]"

    image_parts =
      input_images
      |> Enum.with_index(1)
      |> Enum.map(fn {img, idx} ->
        mime = img[:mime_type] || img["mime_type"] || "image/png"
        data = img[:data] || img["data"] || <<>>
        filename = img[:filename] || img["filename"] || default_image_filename(mime, idx)
        {field_name, filename, mime, data}
      end)

    text_parts ++ image_parts
  end

  defp append_part_if(parts, _key, nil), do: parts
  defp append_part_if(parts, _key, ""), do: parts
  defp append_part_if(parts, key, val), do: parts ++ [{key, to_string(val)}]

  defp default_image_filename("image/jpeg", idx), do: "image_#{idx}.jpg"
  defp default_image_filename("image/webp", idx), do: "image_#{idx}.webp"
  defp default_image_filename("image/gif", idx), do: "image_#{idx}.gif"
  defp default_image_filename(_mime, idx), do: "image_#{idx}.png"

  defp gemini(prompt, opts, provider) do
    image_config =
      %{}
      |> put_if("aspectRatio", Keyword.get(opts, :aspect_ratio))
      |> put_if("imageSize", Keyword.get(opts, :image_size))

    image_parts =
      Enum.map(Keyword.get(opts, :input_images, []), fn img ->
        %{
          "inlineData" => %{
            "mimeType" => img[:mime_type] || img["mime_type"] || "image/png",
            "data" => Base.encode64(img[:data] || img["data"] || "")
          }
        }
      end)

    parts = image_parts ++ [%{"text" => prompt}]

    generation_config = %{"responseModalities" => ["TEXT", "IMAGE"]}

    generation_config =
      if map_size(image_config) == 0,
        do: generation_config,
        else: Map.put(generation_config, "imageConfig", image_config)

    body = %{"contents" => [%{"parts" => parts}], "generationConfig" => generation_config}

    url =
      String.trim_trailing(provider.base_url, "/") <>
        "/models/" <> provider.model <> ":generateContent"

    with {:ok, resp} <-
           HTTP.post(
             url,
             body,
             [provider: provider, auth: :x_goog_api_key] ++
               Keyword.take(opts, [:retry, :redirect, :receive_timeout, :max_response_bytes])
           ) do
      parse_gemini(resp)
    end
  end

  defp parse_openai(%{"data" => [first | _]} = resp, format) do
    cond do
      is_binary(first["b64_json"]) ->
        {:ok,
         %{
           b64: first["b64_json"],
           mime_type: mime_type_for_format(format),
           revised_prompt: first["revised_prompt"],
           usage: resp["usage"]
         }}

      is_binary(first["url"]) ->
        {:ok, %{url: first["url"], usage: resp["usage"]}}

      true ->
        {:error, {:bad_response, resp}}
    end
  end

  defp parse_openai(other, _format), do: {:error, {:bad_response, other}}

  defp parse_gemini(%{"candidates" => candidates} = resp) when is_list(candidates) do
    image =
      candidates
      |> Enum.flat_map(&(get_in(&1, ["content", "parts"]) || []))
      |> Enum.find(fn part -> is_binary(get_in(part, ["inlineData", "data"])) end)

    if image do
      {:ok,
       %{
         b64: get_in(image, ["inlineData", "data"]),
         mime_type: get_in(image, ["inlineData", "mimeType"]) || "image/png",
         usage: resp["usageMetadata"]
       }}
    else
      {:error, {:bad_response, resp}}
    end
  end

  defp parse_gemini(other), do: {:error, {:bad_response, other}}

  defp normalize_provider(provider) do
    case provider |> to_string() |> String.downcase() |> String.trim() do
      p when p in ["openai", "openai_images", "openai-images"] -> "openai"
      p when p in ["gemini", "google", "google_gemini", "nano_banana", "nano-banana"] -> "gemini"
      _ -> ""
    end
  end

  defp normalize_format(nil), do: nil
  defp normalize_format("auto"), do: nil
  defp normalize_format("jpg"), do: "jpeg"
  defp normalize_format(v), do: v

  defp mime_type_for_format("png"), do: "image/png"
  defp mime_type_for_format("webp"), do: "image/webp"
  defp mime_type_for_format(_), do: "image/jpeg"

  defp put_if(map, _k, nil), do: map
  defp put_if(map, _k, ""), do: map
  defp put_if(map, k, v), do: Map.put(map, k, v)
end
