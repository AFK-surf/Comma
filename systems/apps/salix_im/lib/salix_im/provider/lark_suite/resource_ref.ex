defmodule SalixIM.Provider.LarkSuite.ResourceRef do
  @moduledoc "Signed attachment references for Feishu and Lark."

  @separator <<0>>
  @max_ref_bytes 4_096
  @resource_types ~w(file image)

  def encode(scope, signing_key, message_id, file_key, resource_type, region) do
    with :ok <- validate_signing_context(scope, signing_key, region),
         {:ok, locator} <- validate_locator(message_id, file_key, resource_type, region) do
      payload =
        Enum.join(
          [locator["message_id"], locator["file_key"], locator["resource_type"]],
          @separator
        )

      encoded_payload = Base.url_encode64(payload, padding: false)

      encoded_mac =
        payload |> mac(scope, signing_key, region) |> Base.url_encode64(padding: false)

      {:ok, region.resource_prefix <> encoded_payload <> "." <> encoded_mac}
    end
  end

  def decode(resource_ref, scope, signing_key, region) when is_binary(resource_ref) do
    resource_ref = String.trim(resource_ref)

    with :ok <- validate_signing_context(scope, signing_key, region),
         true <- byte_size(resource_ref) <= @max_ref_bytes,
         true <- String.starts_with?(resource_ref, region.resource_prefix),
         [encoded_payload, encoded_mac] <-
           resource_ref
           |> String.replace_prefix(region.resource_prefix, "")
           |> String.split(".", parts: 2),
         {:ok, payload} <- Base.url_decode64(encoded_payload, padding: false),
         {:ok, supplied_mac} <- Base.url_decode64(encoded_mac, padding: false),
         true <- secure_compare(supplied_mac, mac(payload, scope, signing_key, region)),
         [message_id, file_key, resource_type] <-
           :binary.split(payload, @separator, [:global]),
         {:ok, locator} <- validate_locator(message_id, file_key, resource_type, region),
         {:ok, ^resource_ref} <-
           encode(
             scope,
             signing_key,
             locator["message_id"],
             locator["file_key"],
             locator["resource_type"],
             region
           ) do
      {:ok, locator}
    else
      _ -> {:error, invalid_ref_error(region)}
    end
  end

  def decode(_resource_ref, _scope, _signing_key, region), do: {:error, invalid_ref_error(region)}

  defp validate_locator(message_id, file_key, resource_type, region) do
    message_id = clean(message_id)
    file_key = clean(file_key)
    resource_type = clean(resource_type)

    cond do
      message_id == "" ->
        {:error, invalid_ref_error(region)}

      file_key == "" ->
        {:error, invalid_ref_error(region)}

      resource_type not in @resource_types ->
        {:error, invalid_ref_error(region)}

      contains_separator?(message_id) ->
        {:error, invalid_ref_error(region)}

      contains_separator?(file_key) ->
        {:error, invalid_ref_error(region)}

      true ->
        {:ok,
         %{
           "message_id" => message_id,
           "file_key" => file_key,
           "resource_type" => resource_type
         }}
    end
  end

  defp validate_signing_context(scope, signing_key, _region)
       when is_binary(scope) and scope != "" and is_binary(signing_key) and
              byte_size(signing_key) >= 16,
       do: :ok

  defp validate_signing_context(_scope, _signing_key, region),
    do: {:error, invalid_ref_error(region)}

  defp mac(payload, scope, signing_key, region) do
    input = [region.resource_mac_domain, <<byte_size(scope)::unsigned-32>>, scope, payload]
    :crypto.mac(:hmac, :sha256, signing_key, input)
  end

  defp secure_compare(left, right) when is_binary(left) and is_binary(right),
    do: byte_size(left) == byte_size(right) and Plug.Crypto.secure_compare(left, right)

  defp secure_compare(_left, _right), do: false

  defp contains_separator?(value), do: :binary.match(value, @separator) != :nomatch

  defp clean(nil), do: ""
  defp clean(value) when is_binary(value), do: String.trim(value)
  defp clean(value), do: value |> to_string() |> String.trim()

  defp invalid_ref_error(region) do
    "invalid #{region.product} resource_ref; copy the exact resource_ref returned by the latest #{region.product} history, thread, message, or file-list call and retry"
  end
end
