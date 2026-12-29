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

  @image_option_keys [
    :size,
    :quality,
    :format,
    :background,
    :input_fidelity,
    :aspect_ratio,
    :image_size
  ]

  @doc """
  Returns whether an image config or OpenAI image model accepts `input_fidelity`.

  Safe-by-default: only OpenAI `gpt-image-1`, `gpt-image-1.5`, and their dated
  variants (excluding `gpt-image-1-mini*`) return `true`. `gpt-image-2`,
  `dall-e-*`, Gemini, and unknown or future models return `false`.
  """
  @spec supports_input_fidelity?(term()) :: boolean()
  def supports_input_fidelity?(%{} = config) do
    supports_input_fidelity?(config_provider(config), config_model(config))
  end

  def supports_input_fidelity?(model) when is_binary(model) do
    openai_supports_input_fidelity?(model)
  end

  def supports_input_fidelity?(_), do: false

  @spec supports_input_fidelity?(term(), term()) :: boolean()
  def supports_input_fidelity?(provider, model) do
    normalize_provider(provider) == "openai" and openai_supports_input_fidelity?(model)
  end

  defp openai_supports_input_fidelity?(model) when is_binary(model) do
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

  defp openai_supports_input_fidelity?(_), do: false

  @doc """
  Returns whether an image config or OpenAI image model accepts
  `background: "transparent"`.

  Safe-by-default: only OpenAI `gpt-image-1`, `gpt-image-1.5`,
  `gpt-image-1-mini`, and their dated variants return `true`. `gpt-image-2`,
  `dall-e-*`, Gemini, and unknown or future models return `false`.
  """
  @spec supports_transparent_background?(term()) :: boolean()
  def supports_transparent_background?(%{} = config) do
    supports_transparent_background?(config_provider(config), config_model(config))
  end

  def supports_transparent_background?(model) when is_binary(model) do
    openai_supports_transparent_background?(model)
  end

  def supports_transparent_background?(_), do: false

  @spec supports_transparent_background?(term(), term()) :: boolean()
  def supports_transparent_background?(provider, model) do
    normalize_provider(provider) == "openai" and openai_supports_transparent_background?(model)
  end

  defp openai_supports_transparent_background?(model) when is_binary(model) do
    normalized = model |> String.trim() |> String.downcase()

    cond do
      normalized in ["gpt-image-1", "gpt-image-1.5", "gpt-image-1-mini"] ->
        true

      String.starts_with?(normalized, "gpt-image-1-") ->
        true

      String.starts_with?(normalized, "gpt-image-1.5-") ->
        true

      true ->
        false
    end
  end

  defp openai_supports_transparent_background?(_), do: false

  @doc """
  Returns whether an image config or provider accepts OpenAI `size` dimensions
  (e.g. `"1024x1536"`).
  """
  @spec supports_size?(term()) :: boolean()
  def supports_size?(%{} = config), do: supports_size?(config_provider(config))
  def supports_size?(provider), do: normalize_provider(provider) == "openai"

  @doc """
  Returns whether an image config or provider accepts Gemini `image_size`
  tiers (e.g. `"1K"`, `"2K"`, `"4K"`).
  """
  @spec supports_image_size?(term()) :: boolean()
  def supports_image_size?(%{} = config), do: supports_image_size?(config_provider(config))
  def supports_image_size?(provider), do: normalize_provider(provider) == "gemini"

  defp config_provider(%{"provider" => provider}), do: provider
  defp config_provider(%{provider: provider}), do: provider
  defp config_provider(_), do: nil

  defp config_model(%{"model" => model}), do: model
  defp config_model(%{model: model}), do: model
  defp config_model(_), do: nil

  @doc """
  Returns whether an OpenAI image model belongs to the `gpt-image-*` family
  (which supports `output_format` and `background`).
  """
  @spec gpt_image_model?(term()) :: boolean()
  def gpt_image_model?(model) when is_binary(model) do
    model |> String.trim() |> String.downcase() |> String.starts_with?("gpt-image-")
  end

  def gpt_image_model?(_), do: false

  @gpt_image_2_min_pixels 655_360
  @gpt_image_2_max_pixels 8_294_400
  @gpt_image_2_max_side 3_840
  @gpt_image_2_max_aspect 3.0
  @gpt_image_2_grid 16

  @doc """
  Returns whether an OpenAI image model belongs to the `gpt-image-2` family
  (`"gpt-image-2"` and dated snapshots like `"gpt-image-2-2026-01-01"`).
  """
  @spec gpt_image_2_model?(term()) :: boolean()
  def gpt_image_2_model?(model) when is_binary(model) do
    normalized = model |> String.trim() |> String.downcase()
    normalized == "gpt-image-2" or String.starts_with?(normalized, "gpt-image-2-")
  end

  def gpt_image_2_model?(_), do: false

  @doc """
  Normalizes a `"WxH"` size string to satisfy OpenAI `gpt-image-2` constraints:
  both dimensions multiples of 16, max side <= 3840, aspect ratio within
  1:3..3:1, and total pixel count in 655,360..8,294,400.

  Already-valid dimensions, `"auto"`, `nil`, and non-`"WxH"` strings are
  returned unchanged.
  """
  @spec normalize_gpt_image_2_size(term()) :: term()
  def normalize_gpt_image_2_size(size) when is_binary(size) do
    trimmed = String.trim(size)

    case parse_dimensions_string(trimmed) do
      {:ok, w, h} ->
        if valid_gpt_image_2_dimensions?(w, h) do
          "#{w}x#{h}"
        else
          {nw, nh} = snap_gpt_image_2_dimensions(w, h)
          "#{nw}x#{nh}"
        end

      :error ->
        size
    end
  end

  def normalize_gpt_image_2_size(other), do: other

  defp parse_dimensions_string(str) do
    case String.split(String.downcase(str), "x") do
      [ws, hs] ->
        with {w, ""} <- Integer.parse(ws),
             {h, ""} <- Integer.parse(hs),
             true <- w > 0 and h > 0 and w <= 100_000 and h <= 100_000 do
          {:ok, w, h}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp valid_gpt_image_2_dimensions?(w, h) do
    rem(w, @gpt_image_2_grid) == 0 and
      rem(h, @gpt_image_2_grid) == 0 and
      w <= @gpt_image_2_max_side and
      h <= @gpt_image_2_max_side and
      w * h >= @gpt_image_2_min_pixels and
      w * h <= @gpt_image_2_max_pixels and
      max(w, h) <= trunc(@gpt_image_2_max_aspect) * min(w, h)
  end

  defp snap_gpt_image_2_dimensions(w, h) do
    ratio = min(max(w / h, 1.0 / @gpt_image_2_max_aspect), @gpt_image_2_max_aspect)
    area = min(max(w * h * 1.0, @gpt_image_2_min_pixels * 1.0), @gpt_image_2_max_pixels * 1.0)

    wf = :math.sqrt(area * ratio)
    hf = :math.sqrt(area / ratio)

    max_side = max(wf, hf)

    {wf, hf} =
      if max_side > @gpt_image_2_max_side do
        scale = @gpt_image_2_max_side / max_side
        {wf * scale, hf * scale}
      else
        {wf, hf}
      end

    w16 =
      min(
        @gpt_image_2_max_side,
        max(@gpt_image_2_grid, round(wf / @gpt_image_2_grid) * @gpt_image_2_grid)
      )

    h16 =
      min(
        @gpt_image_2_max_side,
        max(@gpt_image_2_grid, round(hf / @gpt_image_2_grid) * @gpt_image_2_grid)
      )

    {w16, h16}
    |> enforce_max_pixels()
    |> enforce_min_pixels()
    |> enforce_aspect_ratio()
  end

  defp enforce_max_pixels({w, h}) when w * h > @gpt_image_2_max_pixels do
    if w >= h,
      do: enforce_max_pixels({w - @gpt_image_2_grid, h}),
      else: enforce_max_pixels({w, h - @gpt_image_2_grid})
  end

  defp enforce_max_pixels(dims), do: dims

  defp enforce_min_pixels({w, h}) when w * h < @gpt_image_2_min_pixels do
    cond do
      w <= h and w + @gpt_image_2_grid <= @gpt_image_2_max_side ->
        enforce_min_pixels({w + @gpt_image_2_grid, h})

      h + @gpt_image_2_grid <= @gpt_image_2_max_side ->
        enforce_min_pixels({w, h + @gpt_image_2_grid})

      true ->
        {w, h}
    end
  end

  defp enforce_min_pixels(dims), do: dims

  defp enforce_aspect_ratio({w, h}) when w > 3 * h do
    if (w - @gpt_image_2_grid) * h >= @gpt_image_2_min_pixels do
      enforce_aspect_ratio({w - @gpt_image_2_grid, h})
    else
      enforce_aspect_ratio({w, h + @gpt_image_2_grid})
    end
  end

  defp enforce_aspect_ratio({w, h}) when h > 3 * w do
    if w * (h - @gpt_image_2_grid) >= @gpt_image_2_min_pixels do
      enforce_aspect_ratio({w, h - @gpt_image_2_grid})
    else
      enforce_aspect_ratio({w + @gpt_image_2_grid, h})
    end
  end

  defp enforce_aspect_ratio(dims), do: dims

  @doc """
  Filters OpenAI image options against the target model's supported parameters.
  """
  @spec sanitize_openai_opts(term(), keyword()) :: keyword()
  def sanitize_openai_opts(model, opts) when is_list(opts) do
    opts =
      if supports_input_fidelity?(model),
        do: opts,
        else: Keyword.delete(opts, :input_fidelity)

    opts =
      if gpt_image_model?(model),
        do: opts,
        else: Keyword.drop(opts, [:format, :background])

    opts =
      if transparent_background?(Keyword.get(opts, :background)) and
           not supports_transparent_background?(model),
         do: Keyword.delete(opts, :background),
         else: opts

    if gpt_image_2_model?(model) and Keyword.has_key?(opts, :size),
      do: Keyword.update!(opts, :size, &normalize_gpt_image_2_size/1),
      else: opts
  end

  defp transparent_background?(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase() == "transparent"

  defp transparent_background?(value) when is_atom(value) and not is_nil(value),
    do: value |> Atom.to_string() |> transparent_background?()

  defp transparent_background?(_), do: false

  @doc """
  Returns the effective image options map for logging and archiving, applying
  the same provider/model capability filter used on the wire.
  """
  @spec effective_image_options(term(), term(), keyword()) :: map()
  def effective_image_options(provider, model, opts) when is_list(opts) do
    opts =
      case normalize_provider(provider) do
        "openai" ->
          model
          |> sanitize_openai_opts(opts)
          |> Keyword.drop([:aspect_ratio, :image_size])

        "gemini" ->
          Keyword.drop(opts, [:format, :size, :background, :input_fidelity])

        _ ->
          opts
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

  @doc """
  Generates an image and returns its binary `:bytes`, MIME type, and normalized
  token counts under `:usage`. Pass `:stream_url` to leave URL responses
  available to a streaming consumer. Unreported token counts are omitted. The raw
  provider usage remains available under `:provider_usage`.
  """
  @spec generate_bytes(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def generate_bytes(prompt, opts) do
    with {:ok, result} <- generate(prompt, opts) do
      metadata = %{
        revised_prompt: result[:revised_prompt],
        usage: normalize_usage(result[:usage]),
        provider_usage: result[:usage]
      }

      case {result, opts[:stream_url]} do
        {%{url: url}, true} ->
          {:ok, Map.put(metadata, :url, url)}

        _ ->
          with {:ok, bytes, mime_type} <- image_bytes(result, opts) do
            {:ok, Map.merge(metadata, %{bytes: bytes, mime_type: mime_type})}
          end
      end
    end
  end

  defp image_bytes(%{b64: b64, mime_type: mime_type}, _opts) do
    case Base.decode64(b64) do
      {:ok, bytes} -> {:ok, bytes, mime_type}
      :error -> {:error, :invalid_image_base64}
    end
  end

  defp image_bytes(%{url: url}, opts) do
    case HTTP.download(url, opts) do
      {:ok, bytes, ""} -> {:ok, bytes, "application/octet-stream"}
      result -> result
    end
  end

  defp normalize_usage(usage) when is_map(usage) do
    for {key, value} <- [
          input_tokens: usage["input_tokens"] || usage["promptTokenCount"],
          output_tokens: usage["output_tokens"] || usage["candidatesTokenCount"],
          total_tokens: usage["total_tokens"] || usage["totalTokenCount"]
        ],
        is_integer(value) and value >= 0,
        into: %{},
        do: {key, value}
  end

  defp normalize_usage(_), do: %{}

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

      with {:ok, resp} <-
             HTTP.post(
               "/v1/images/generations",
               body,
               opts
               |> Keyword.take([
                 :max_response_bytes,
                 :receive_timeout,
                 :retry,
                 :return_error_body
               ])
               |> Keyword.put_new(:retry, false)
             ) do
        parse_openai(resp, Keyword.get(opts, :format, "png"))
      end
    end
  end

  defp openai(prompt, opts, provider) do
    sanitized = sanitize_openai_opts(provider.model, opts)
    input_images = Keyword.get(opts, :input_images, [])
    base_url = String.trim_trailing(provider.base_url, "/")

    http_opts =
      opts
      |> Keyword.take([
        :retry,
        :redirect,
        :receive_timeout,
        :max_response_bytes,
        :return_error_body
      ])
      |> Keyword.put_new(:retry, false)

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

    http_opts =
      opts
      |> Keyword.take([
        :retry,
        :redirect,
        :receive_timeout,
        :max_response_bytes,
        :return_error_body
      ])
      |> Keyword.put_new(:retry, false)

    with {:ok, resp} <-
           HTTP.post(
             url,
             body,
             [provider: provider, auth: :x_goog_api_key] ++ http_opts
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
