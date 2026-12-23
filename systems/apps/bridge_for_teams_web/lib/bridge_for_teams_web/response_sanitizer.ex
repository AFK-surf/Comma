defmodule BridgeForTeamsWeb.ResponseSanitizer do
  @moduledoc """
  Best-effort hygiene redactor for secret-like fields, URLs, and credential-
  bearing strings before returning operational data to clients.

  This is a display/response hygiene layer, not a security containment
  boundary: secret isolation is enforced by authorization, token custody, and
  egress policies.
  """

  alias SalixStore.CredentialRedaction

  @secret_keys ~w(
    access_token
    api_key
    app_secret
    authorization
    bot_token
    chat_id
    chat_name
    client_secret
    cookie
    encrypt_key
    from_user_id
    group_name
    id_token
    oauth_token
    open_id
    password
    private_key
    refresh_token
    secret
    sender_open_id
    sender_union_id
    sender_user_id
    set_cookie
    signing_secret
    source_user_id
    target_chat_id
    target_chat_name
    token
    user_id
    verification_token
  )

  def sanitize(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def sanitize(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def sanitize(%Date{} = value), do: Date.to_iso8601(value)
  def sanitize(%Time{} = value), do: Time.to_iso8601(value)

  def sanitize(value) when is_map(value) do
    Map.new(value, fn {key, nested} ->
      key_string = to_string(key)

      cond do
        secret_key?(key_string) ->
          {key, "[REDACTED]"}

        url_key?(key_string) and is_binary(nested) ->
          {key, sanitize_url(nested)}

        html_key?(key_string) and is_binary(nested) ->
          if CredentialRedaction.contains_html_credential?(nested),
            do: {key, "[REDACTED]"},
            else: {key, nested}

        true ->
          {key, sanitize(nested)}
      end
    end)
  end

  def sanitize(value) when is_list(value), do: Enum.map(value, &sanitize/1)
  def sanitize(value) when is_tuple(value), do: value |> Tuple.to_list() |> sanitize()

  def sanitize(value) when is_binary(value) do
    cond do
      http_url_string?(value) ->
        sanitize_url(value)

      CredentialRedaction.contains_credential?(value) ->
        "[REDACTED]"

      true ->
        value
    end
  end

  def sanitize(value), do: value

  def sanitize_url(value) do
    CredentialRedaction.sanitize_url(value, @secret_keys)
  end

  defp http_url_string?(value) do
    trimmed = String.trim(value)

    if trimmed != "" and not Regex.match?(~r/\s/, trimmed) do
      case URI.parse(trimmed) do
        %URI{scheme: scheme, host: host}
        when is_binary(scheme) and is_binary(host) and host != "" ->
          String.downcase(scheme) in ["http", "https"]

        _ ->
          false
      end
    else
      false
    end
  end

  defp secret_key?(key) do
    normalized = key |> to_string() |> String.downcase() |> String.replace("-", "_")
    normalized in @secret_keys
  end

  defp url_key?(key) do
    key
    |> String.downcase()
    |> then(&(String.ends_with?(&1, "url") or String.ends_with?(&1, "uri")))
  end

  defp html_key?(key) do
    normalized = String.downcase(key)
    normalized == "html" or String.ends_with?(normalized, "_html")
  end
end
