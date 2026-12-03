defmodule SalixIM.Diagnostics do
  @moduledoc false

  require Logger

  # What a diagnostic of a `privacy` Group's Feishu or Lark connect may keep:
  # connect-level state and failures, never which chat, message, thread or
  # event it was about (`SalixIM.PrivacyCftRouter`).
  @privacy_fields ~w(provider source domain event_type severity status reason_class summary
                     tenant_id group_id connect_id app_id provider_event_type callback_mode
                     delivery_state operation_api receive_id_type)a

  @doc """
  Emit one sanitized IM diagnostic map to the configured sink. A diagnostic of
  a `privacy` Group's Feishu or Lark connect keeps only connect-level fields,
  and an ignored event of one is not emitted at all.
  """
  @spec emit(map()) :: :ok
  def emit(diagnostic) when is_map(diagnostic) do
    case SystemsRuntime.get_env(:salix_im, :diagnostic_sink) do
      nil ->
        :ok

      sink ->
        case privacy_redact(diagnostic) do
          :skip -> :ok
          diagnostic -> deliver(sink, diagnostic)
        end
    end
  end

  def emit(_diagnostic), do: :ok

  defp privacy_redact(%{provider: provider, group_id: group_id} = diagnostic)
       when provider in ["feishu", "lark"] and is_binary(group_id) and group_id != "" do
    if privacy_group?(group_id) do
      if diagnostic[:status] == "ignored",
        do: :skip,
        else: Map.take(diagnostic, @privacy_fields)
    else
      diagnostic
    end
  end

  defp privacy_redact(diagnostic), do: diagnostic

  # A Group that cannot be read keeps its diagnostic without chat or message
  # fields: those are what a privacy Group must not keep.
  defp privacy_group?(group_id) do
    case SalixIM.GroupDirectory.get_group(group_id) do
      {:ok, group} -> group["project_kind"] == "privacy"
      {:error, :not_found} -> false
      {:error, _reason} -> true
    end
  rescue
    _exception -> true
  catch
    _kind, _reason -> true
  end

  defp deliver(sink, diagnostic) do
    case sink do
      sink when is_function(sink, 1) ->
        safe_call(fn -> sink.(diagnostic) end)

      {module, function} when is_atom(module) and is_atom(function) ->
        safe_call(fn -> apply(module, function, [diagnostic]) end)

      module when is_atom(module) ->
        safe_call(fn -> module.record(diagnostic) end)

      other ->
        Logger.warning("salix im diagnostic sink ignored invalid config: #{inspect(other)}")
        :ok
    end
  end

  defp safe_call(fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.warning("salix im diagnostic sink failed: #{Exception.message(error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("salix im diagnostic sink failed: #{inspect({kind, reason})}")
      :ok
  end
end
