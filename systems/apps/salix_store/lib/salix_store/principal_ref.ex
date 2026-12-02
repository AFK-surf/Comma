defmodule SalixStore.PrincipalRef do
  @moduledoc """
  Decodes member references from server-sealed origins. The inbound provider
  comes from the origin or the Conversation's source message. Older internal
  deliveries carry the provider only in the sealed namespace. A malformed
  reference names no principal.
  """

  # Discord is a recognized Conversation channel without a recipient identity.
  @providers SalixStore.IMProviders.connect_providers() ++ ["discord"]
  @provider_namespaces Enum.map(@providers, &(&1 <> "_user"))

  @type principal :: {:comma_user, binary()} | {:provider_user, binary(), binary()}

  @spec from_origin(map(), map()) :: principal() | nil
  def from_origin(origin, ref) do
    case {value(origin, "provider", :provider), origin} do
      {"internal", %{"source_provider" => provider}} ->
        decode_ref(ref, {:source_provider, provider})

      {"internal", %{source_provider: provider}} ->
        decode_ref(ref, {:source_provider, provider})

      {"internal", _} ->
        provider_actor? =
          value(origin, "source_actor_type", :source_actor_type) == "provider_user"

        decode_ref(ref, {:historical_conversation, provider_actor?})

      {provider, _} ->
        decode(ref, provider)
    end
  end

  @spec decode(map() | nil, term()) :: principal() | nil
  def decode(ref, provider), do: decode_ref(ref, {:provider, provider})

  defp decode_ref(%{} = ref, source) do
    connect = value(ref, "connect_id", :connect_id)
    subject = value(ref, "subject_id", :subject_id)

    case ref do
      %{"namespace" => namespace} -> namespaced(namespace, source, connect, subject)
      %{namespace: namespace} -> namespaced(namespace, source, connect, subject)
      _ -> legacy(text(connect), text(subject))
    end
  end

  defp decode_ref(nil, _source), do: nil

  defp namespaced("comma_user", source, nil, subject)
       when source in [
              {:historical_conversation, false},
              {:provider, nil},
              {:provider, ""},
              {:provider, "internal"}
            ] do
    case identifier(subject) do
      {:ok, subject} -> {:comma_user, subject}
      :error -> nil
    end
  end

  defp namespaced(namespace, {source, provider}, connect, subject)
       when source in [:provider, :source_provider] and provider in @providers do
    if namespace == provider <> "_user", do: provider_user(connect, subject)
  end

  defp namespaced(namespace, {:historical_conversation, _provider_actor?}, connect, subject)
       when namespace in @provider_namespaces,
       do: provider_user(connect, subject)

  defp namespaced(_namespace, _source, _connect, _subject), do: nil

  defp provider_user(connect, subject) do
    with {:ok, connect} <- identifier(connect),
         {:ok, subject} <- identifier(subject) do
      {:provider_user, connect, subject}
    else
      _ -> nil
    end
  end

  defp legacy(_connect, ""), do: nil
  defp legacy("", subject), do: {:comma_user, subject}
  defp legacy(connect, subject), do: {:provider_user, connect, subject}

  defp identifier(value) when is_binary(value) do
    value = String.trim(value)

    if value != "" and String.valid?(value) and not String.contains?(value, "|"),
      do: {:ok, value},
      else: :error
  end

  defp identifier(_value), do: :error

  defp value(map, string_key, atom_key) do
    Map.get(map, string_key, Map.get(map, atom_key))
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)

  defp text(value) when is_atom(value) or is_number(value),
    do: value |> to_string() |> String.trim()

  defp text(_value), do: ""
end
