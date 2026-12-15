defmodule SalixStore.VoiceDevicePolicy do
  @moduledoc "Fail-closed origin gate for personal device access during voice calls."

  @denied_message "voice_device_access_denied: computer access during a voice call requires an authenticated Comma app call; phone (PSTN), Signal, and system-key calls cannot access local computers."

  @spec denied_message() :: String.t()
  def denied_message, do: @denied_message

  @spec denied_voice_context?(term()) :: boolean()
  def denied_voice_context?(ctx), do: match?({:error, _}, authorize_origins(ctx))

  @spec caller_user_id(term()) :: String.t() | nil
  def caller_user_id(ctx) do
    case authorize_origins(ctx) do
      {:ok, user_id} when is_binary(user_id) and user_id != "" -> user_id
      _ -> nil
    end
  end

  @doc "Whether any trusted voice origin in `ctx` carries `voice_cua_mode: true`."
  @spec voice_cua_mode?(term()) :: boolean()
  def voice_cua_mode?(ctx) do
    ctx
    |> extract_origins()
    |> Enum.any?(&voice_cua_origin?/1)
  end

  @doc """
  The device a trusted Quick CUA call names, when every origin in `ctx` is such a call naming the same device.
  A target hint only: it never authorizes the device.
  """
  @spec cua_device_id(term()) :: String.t() | nil
  def cua_device_id(ctx) do
    origins = extract_origins(ctx)

    with {:ok, _user_id} <- authorize_origins(ctx),
         true <- origins != [] and Enum.all?(origins, &voice_cua_origin?/1),
         [id] when is_binary(id) and id != "" <-
           origins
           |> Enum.map(&field(field(&1, "provider_context"), "voice_cua_device_id"))
           |> Enum.uniq() do
      id
    else
      _ -> nil
    end
  end

  @doc """
  Whether a computer-use call acts on the physical screen: its trusted origins (or, without them, its bound origin)
  are voice calls (phone or Quick CUA) or carry a voice caller propagated to a Worker. The bound origin alone does
  not decide: an unnamed batch binds its one chat person even when a voice call waits too. A batch of voice and
  non-voice origins, or voice origins left by a call that names none of several people, is `:ambiguous`.
  """
  @spec direct_screen(term()) :: boolean() | :ambiguous
  def direct_screen(ctx) do
    trusted = List.wrap(is_map(ctx) && field(ctx, "trusted_origins")) |> Enum.filter(&is_map/1)
    origins = if trusted == [], do: List.wrap(SalixStore.ActingPerson.origin(ctx)), else: trusted

    case origins |> Enum.map(&voice_bound_origin?/1) |> Enum.uniq() do
      # An unnamed call of several people keeps only its non-person origins: the chats it also answers are gone.
      [true] -> if SalixStore.ActingPerson.unnamed?(ctx), do: :ambiguous, else: true
      [false] -> false
      [] -> false
      _ -> :ambiguous
    end
  end

  defp voice_bound_origin?(origin) do
    caller = field(origin, "voice_caller_user_id")
    field(origin, "provider") == "voice" or (is_binary(caller) and String.trim(caller) != "")
  end

  defp voice_cua_origin?(origin) do
    field(origin, "provider") == "voice" and
      case field(origin, "provider_context") do
        %{} = provider_ctx -> field(provider_ctx, "voice_cua_mode") == true
        _ -> false
      end
  end

  @spec authorize_origins(term()) :: :ok | {:ok, String.t()} | {:error, String.t()}
  def authorize_origins(ctx) do
    origins = extract_origins(ctx)

    if Enum.any?(origins, &(field(&1, "voice_device_access_denied") == true)) do
      {:error, @denied_message}
    else
      voice_origins = Enum.filter(origins, &(field(&1, "provider") == "voice"))

      propagated_users =
        origins
        |> Enum.map(&field(&1, "voice_caller_user_id"))
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))

      case {voice_origins, propagated_users} do
        {[], []} ->
          :ok

        {[], users} ->
          case Enum.uniq(users) do
            [user_id] -> {:ok, user_id}
            _ -> {:error, @denied_message}
          end

        {voice_origins, users} ->
          with {:ok, user_id} <- authorize_voice_origins(voice_origins),
               true <- Enum.all?(users, &(&1 == user_id)) do
            {:ok, user_id}
          else
            _ -> {:error, @denied_message}
          end
      end
    end
  end

  @doc false
  def field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp extract_origins(ctx) when is_map(ctx) do
    list = List.wrap(Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins"))
    single = SalixStore.ActingPerson.origin(ctx)
    if(is_map(single), do: [single | list], else: list) |> Enum.filter(&is_map/1)
  end

  defp extract_origins(_ctx), do: []

  defp authorize_voice_origins(voice_origins) do
    Enum.reduce_while(voice_origins, {:ok, nil}, fn origin, {:ok, acc_user} ->
      case voice_origin_user_id(origin) do
        {:ok, user_id} when is_nil(acc_user) or acc_user == user_id -> {:cont, {:ok, user_id}}
        _ -> {:halt, {:error, @denied_message}}
      end
    end)
  end

  defp voice_origin_user_id(origin) do
    with %{} = provider_ctx <- field(origin, "provider_context"),
         "websocket" <- field(provider_ctx, "voice_carrier"),
         "api_key" <- field(provider_ctx, "voice_caller_kind"),
         principal when is_binary(principal) <- field(provider_ctx, "api_key_principal"),
         ["api_key", key_id, "comma_user", user_id] <- String.split(principal, "|", parts: 4),
         true <- valid_part?(key_id) and valid_part?(user_id) do
      {:ok, user_id}
    else
      _ -> :error
    end
  end

  defp valid_part?(part),
    do: is_binary(part) and String.trim(part) != "" and not String.contains?(part, "|")
end
