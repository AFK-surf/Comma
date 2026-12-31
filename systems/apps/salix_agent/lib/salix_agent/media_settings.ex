defmodule SalixAgent.MediaSettings do
  @moduledoc """
  The platform's media settings: the image generation, video generation,
  vision describer and analyzer configurations an Agent without a template
  uses. A global template carries the same four configurations; an Agent that
  holds a model choice (`SalixAgent.ModelChoice`) has no template, so it takes
  these. The platform pays for them, as for a global template's.

  Storage: `ctl/system/media_settings.json`, one platform record, written with
  a conditional put so concurrent edits do not overwrite each other.
  """

  alias SalixStore.{Keys, S3}

  @purposes ~w(image_config image_ops_config video_config vision_describer_config analyze_config)
  @model_slots ~w(image_config video_config 3d_config)
  @image_op_keys ~w(remove_bg upscale quick_edit split_layers split_layers_foreground split_layers_background)

  def purposes, do: @purposes
  def image_op_keys, do: @image_op_keys

  @doc "The settings, `%{}` when none are stored. Each purpose holds a map."
  @spec get() :: {:ok, map()} | {:error, term()}
  def get do
    case read() do
      {:ok, settings, _etag} -> {:ok, settings}
      error -> error
    end
  end

  @doc """
  Replace the settings. Each purpose is a configuration map, or `nil` or `%{}`
  to clear it; other keys are refused.
  """
  @spec put(map()) :: {:ok, map()} | {:error, term()}
  def put(settings), do: put(settings, nil)

  @doc "Replace the settings only if they still match the expected snapshot."
  def put(settings, expected) when is_map(settings) do
    with :ok <- validate(settings),
         {:ok, current, etag} <- read(),
         :ok <- matches_snapshot(current, expected) do
      next =
        settings
        |> Map.take(@purposes)
        |> normalize_image_ops()
        |> Map.reject(fn {_k, v} -> v in [nil, %{}] end)

      write(Map.merge(Map.take(current, ["3d_config"]), next), etag)
    end
  end

  def put(_settings, _expected), do: {:error, :invalid_media_settings}

  @doc "Change only model IDs in the platform media settings."
  def update_models(models, expected \\ nil) when is_map(models) do
    if Enum.all?(models, fn {purpose, model} ->
         purpose in @model_slots and
           (is_nil(model) or (is_binary(model) and byte_size(model) in 1..200))
       end) do
      with {:ok, current, etag} <- read(),
           :ok <- matches_snapshot(current, expected) do
        write(with_models(current, models), etag)
      end
    else
      {:error, :invalid_media_settings}
    end
  end

  @doc "Apply a model-only update to a settings snapshot."
  def with_models(settings, models) do
    Enum.reduce(models, settings, fn {purpose, model}, acc ->
      current = Map.get(acc, purpose, %{})
      next = if model, do: Map.put(current, "model", model), else: Map.delete(current, "model")

      if map_size(next) == 0,
        do: Map.delete(acc, purpose),
        else: Map.put(acc, purpose, next)
    end)
  end

  defp matches_snapshot(_current, nil), do: :ok
  defp matches_snapshot(current, current), do: :ok
  defp matches_snapshot(_current, _expected), do: {:error, :conflict}

  defp write(settings, etag) do
    body = Jason.encode!(settings)
    opts = if etag, do: [if_match: etag], else: [if_none_match: "*"]

    case S3.put(Keys.ctl_system_media_settings(), body, opts) do
      {:ok, _} -> {:ok, settings}
      {:error, :precondition_failed} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  defp validate(settings) do
    if Enum.all?(settings, &valid_entry?/1),
      do: :ok,
      else: {:error, :invalid_media_settings}
  end

  defp valid_entry?({"image_ops_config", nil}), do: true

  defp valid_entry?({"image_ops_config", value}) when is_map(value) do
    Enum.all?(value, fn {op_key, op_cfg} ->
      op_key in @image_op_keys and valid_image_op_config?(op_cfg)
    end)
  end

  defp valid_entry?({key, value}),
    do: key in @purposes and (is_nil(value) or is_map(value))

  defp valid_image_op_config?(nil), do: true
  defp valid_image_op_config?(cfg) when cfg == %{}, do: true

  defp valid_image_op_config?(cfg) when is_map(cfg) do
    not Map.has_key?(cfg, "credential_scope") and
      not Map.has_key?(cfg, "account_pool_tenant") and
      optional_binary?(cfg["provider"]) and
      optional_binary?(cfg["model"]) and
      valid_provider_config?(cfg["provider_config"])
  end

  defp valid_image_op_config?(_), do: false

  defp valid_provider_config?(nil), do: true

  defp valid_provider_config?(pc) when is_map(pc) do
    optional_binary?(pc["base_url"]) and
      optional_binary?(pc["api_key"]) and
      optional_binary?(pc["api_key_env"])
  end

  defp valid_provider_config?(_), do: false

  defp optional_binary?(nil), do: true
  defp optional_binary?(v), do: is_binary(v)

  defp normalize_image_ops(%{"image_ops_config" => %{} = ops} = settings) do
    cleaned =
      ops
      |> Map.take(@image_op_keys)
      |> Enum.reduce(%{}, fn
        {k, v}, acc when is_map(v) and map_size(v) > 0 ->
          sanitized = Map.drop(v, ["credential_scope", "account_pool_tenant"])
          if map_size(sanitized) > 0, do: Map.put(acc, k, sanitized), else: acc

        _, acc ->
          acc
      end)

    Map.put(settings, "image_ops_config", cleaned)
  end

  defp normalize_image_ops(settings), do: settings

  defp read do
    case S3.get(Keys.ctl_system_media_settings()) do
      {:ok, %{body: body, etag: etag}} ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) ->
            {:ok,
             map
             |> Map.take(["3d_config" | @purposes])
             |> normalize_image_ops()
             |> Map.reject(fn {_k, v} -> v in [nil, %{}] end), etag}

          _ ->
            {:error, :invalid_media_settings}
        end

      {:error, :not_found} ->
        {:ok, %{}, nil}

      {:error, _} = error ->
        error
    end
  end
end
