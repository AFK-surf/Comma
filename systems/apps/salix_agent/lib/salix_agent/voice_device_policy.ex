defmodule SalixAgent.VoiceDevicePolicy do
  @moduledoc "Fail-closed device gate for voice calls: origin policy + device owner_user_id check."

  alias SalixAgent.{EnvDispatch, Stations}
  alias SalixStore.VoiceDevicePolicy, as: OriginPolicy

  defdelegate denied_message, to: OriginPolicy
  defdelegate denied_voice_context?(ctx), to: OriginPolicy

  @spec authorize!(term(), keyword()) :: :ok
  def authorize!(ctx, opts \\ []) do
    case authorize(ctx, opts) do
      :ok -> :ok
      {:error, message} -> raise(message)
    end
  end

  @spec authorize(term(), keyword()) :: :ok | {:error, String.t()}
  def authorize(ctx, opts \\ []) do
    case OriginPolicy.authorize_origins(ctx) do
      :ok ->
        :ok

      {:ok, caller_user_id} ->
        if owner_allowed?(ctx, caller_user_id, opts[:device_ids] || []),
          do: :ok,
          else: {:error, OriginPolicy.denied_message()}

      {:error, _} = error ->
        error
    end
  end

  defp owner_allowed?(_ctx, _caller_user_id, []), do: true

  defp owner_allowed?(ctx, caller_user_id, device_ids) do
    case OriginPolicy.field(ctx, "agent_id") do
      agent_id when is_binary(agent_id) and agent_id != "" ->
        Enum.all?(device_ids, &device_owner_allowed?(agent_id, caller_user_id, &1))

      _ ->
        true
    end
  end

  defp device_owner_allowed?(_agent_id, _caller_user_id, id)
       when not is_binary(id) or id in ["", "self"],
       do: true

  defp device_owner_allowed?(agent_id, caller_user_id, device_id) do
    if Stations.station_id(%{device_id: device_id}) do
      true
    else
      case lookup_device_owner(agent_id, device_id) do
        {:ok, owner} when is_binary(owner) and owner != "" -> owner == caller_user_id
        {:ok, owner} when owner in [nil, ""] -> true
        :error -> false
      end
    end
  end

  defp lookup_device_owner(agent_id, device_id) do
    case EnvDispatch.device_owner(agent_id, device_id) do
      {:ok, owner} ->
        {:ok, owner}

      :unsupported ->
        case EnvDispatch.get_device(agent_id, device_id) do
          {:ok, %{} = device} ->
            owner =
              OriginPolicy.field(device, "owner_user_id") ||
                case OriginPolicy.field(device, "meta") do
                  %{} = meta -> OriginPolicy.field(meta, "owner_user_id")
                  _ -> nil
                end

            {:ok, owner}

          _ ->
            :error
        end

      _ ->
        :error
    end
  end
end
