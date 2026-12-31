defmodule SalixAgent.MediaBilling do
  @moduledoc false

  alias SalixAgent.{LLMMetering, MediaSettings, PlatformModels}

  def acquire(ctx, config, kind, component, unit, quantity, timeout_ms) do
    if tenant_funded?(config) do
      {:ok, :exempt}
    else
      with {:ok, billing} <-
             LLMMetering.resolve_billing_context(ctx.agent_id, ctx[:billing_context], config),
           call when is_binary(call) and call != "" <- ctx[:tool_call_id],
           session when is_binary(session) and session != "" <- ctx[:session_id],
           module when is_atom(module) and not is_nil(module) <- adapter() do
        config
        |> route(kind, component, unit)
        |> Map.merge(%{
          billing_account_id: billing["billing_account_id"],
          idempotency_key: Jason.encode!([ctx.agent_id, session, call]),
          quantity: quantity,
          timeout_ms: timeout_ms
        })
        |> module.acquire()
      else
        {:error, _} = error -> error
        _ -> {:error, :media_billing_context_missing}
      end
    end
  end

  def validate_settings(current, next) do
    image = next["image_config"]
    video = next["video_config"]
    current_ops = current["image_ops_config"] || %{}
    next_ops = next["image_ops_config"] || %{}

    with :ok <-
           validate_change(
             current["image_config"],
             image,
             "image",
             ~w(image:low image:medium image:high),
             "image"
           ),
         :ok <-
           validate_change(
             current["video_config"],
             video,
             "video",
             ~w(video_second:480p video_second:720p video_second:1080p),
             "second"
           ) do
      Enum.reduce_while(MediaSettings.image_op_keys(), :ok, fn op, :ok ->
        config = next_ops[op]

        case validate_change(
               current_ops[op],
               config,
               "image",
               [image_op_component(config)],
               "image"
             ) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp image_op_component(%{"quality" => quality}) when quality in ~w(low medium high),
    do: "image:" <> quality

  defp image_op_component(_config), do: "image:medium"

  def validate_transcription(_current, nil), do: :ok
  def validate_transcription(current, current), do: :ok

  def validate_transcription(current, %{"profile_id" => id, "model" => model} = next)
      when is_binary(id) and id != "" and is_binary(model) and model != "" do
    fields = ~w(profile_id model protocol)

    if Enum.all?(fields, &(current[&1] == next[&1])) do
      :ok
    else
      with {:ok, config} <- PlatformModels.transcription_config(next) do
        validate_change(nil, config, "audio", ["model_seconds"], "second")
      end
    end
  end

  def validate_transcription(_current, _next), do: {:error, :invalid_platform_models}

  defp validate_change(current, current, _kind, _component, _unit), do: :ok
  defp validate_change(_current, nil, _kind, _component, _unit), do: :ok

  defp validate_change(_current, config, kind, components, unit) when is_map(config) do
    request = route(config, kind, nil, unit)

    cond do
      request.sku == "" or tenant_funded?(config) ->
        :ok

      not is_binary(request.sku) or not is_binary(request.provider) ->
        {:error, :invalid_media_settings}

      true ->
        validate_prices(adapter(), request, components)
    end
  end

  defp validate_change(_current, _next, _kind, _component, _unit),
    do: {:error, :invalid_media_settings}

  defp validate_prices(nil, _request, _components), do: :ok

  defp validate_prices(module, request, components) do
    at = SystemsClock.utc_now()

    Enum.reduce_while(components, :ok, fn component, :ok ->
      case module.quote(%{request | component: component}, at) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp route(config, kind, component, unit) do
    provider = config["provider"] || "legacy"

    %{
      resource_kind: kind,
      provider: provider,
      canonical_provider: canonical_provider(kind, normalized_provider(provider)),
      sku: config["model"] || "",
      catalog_model:
        config["catalog_id"] || config["catalog_model"] ||
          catalog_model(config["provider_config"]),
      component: component,
      meter_unit: unit
    }
  end

  defp catalog_model(%{"catalog_model" => id}), do: id
  defp catalog_model(_), do: nil

  defp normalized_provider(provider) when is_binary(provider),
    do: provider |> String.trim() |> String.downcase()

  defp normalized_provider(_), do: nil

  defp canonical_provider("video", provider)
       when provider in ~w(volcengine ark doubao seedance2 seedance-2),
       do: "seedance"

  defp canonical_provider("image", provider)
       when provider in ~w(nano-banana nano_banana google_gemini),
       do: "gemini"

  defp canonical_provider("image", provider) when provider in ~w(openai_images openai-images),
    do: "openai"

  defp canonical_provider(_kind, _provider), do: nil

  def submitted(:exempt, _provider_id), do: :ok
  def submitted(job, provider_id), do: adapter().mark_submitted(job, provider_id)

  def settle(:exempt, _quantity), do: :ok
  def settle(job, quantity), do: adapter().settle(job, quantity)

  def fail(:exempt), do: :ok
  def fail(job), do: adapter().fail(job)

  defp adapter, do: SystemsRuntime.get_env(:salix_agent, :media_billing_mod)

  def tenant_funded?(config) do
    LLMMetering.tenant_funded_route?(config) or
      match?(
        %{"provider_config" => %{"account_pool" => "codex"}, "account_pool_tenant" => tenant}
        when is_binary(tenant) and tenant != "",
        config
      )
  end
end
