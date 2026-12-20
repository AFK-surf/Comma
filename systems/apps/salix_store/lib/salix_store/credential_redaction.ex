defmodule SalixStore.CredentialRedaction do
  @moduledoc """
  Best-effort credential detection and hygiene redaction for untrusted text,
  logs, and operational payloads.

  This is a hygiene layer, not a containment boundary: secret containment is
  enforced by egress proxies, token custody, and authorization policies.

  Free text may discuss credential field names. A match needs an assignment
  with a value, a known credential literal, or a URL that carries userinfo or
  a signed/secret query or fragment value.
  """

  @credential_assignment ~r/(?<![A-Za-z0-9])(?:authorization|(?:(?:app|client|signing)[_-]?)?secret|verification[_-]?token|encrypt[_-]?key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|oauth[_-]?token|private[_-]?key|set-cookie|cookie|password)["'`]?\s*[:=]\s*["'`]?[^\s"'`,;}\]]/i
  @credential_url_keys ~w(
    authorization auth token access_token refresh_token id_token oauth_token jwt
    api_key apikey key secret app_secret client_secret signing_secret
    encrypt_key verification_token bot_token private_key cookie set-cookie
    set_cookie password passwd signature sig pub_secret
    x-amz-signature x-amz-credential x-amz-security-token
    x-goog-signature x-goog-credential googleaccessid awsaccesskeyid
  )
  @raw_uri ~r/\b[a-z][a-z0-9+.-]*:\/\/[^\s<>"']+/i
  # Owner decision: Slack Triage receipts and the source reader withhold Bearer
  # spans before hashing, so message text never rejects a run for Bearer.
  # Bearer elsewhere in a bundle and every other literal keep rejecting.
  @bearer_credential ~r/\bBearer\s+\S+/i
  @bearer_withheld "[Bearer-credential withheld]"
  @credential_literal_patterns [
    @bearer_credential,
    ~r/\bxox[baprs]-[A-Za-z0-9-]+\b/i,
    ~r/\bsk-(?:live|test)-[A-Za-z0-9_-]+\b/i,
    ~r/\bsk-[A-Za-z0-9_-]{12,}\b/,
    ~r/\bgh[pousr]_[A-Za-z0-9]{20,}\b/,
    ~r/\bglpat-[A-Za-z0-9_-]{16,}\b/i,
    ~r/\bAKIA[0-9A-Z]{16}\b/,
    ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----/
  ]

  @doc "Preserve authorized source text; withhold credential-bearing tool text."
  @spec redact_untrusted_text(binary()) :: binary()
  def redact_untrusted_text(text) when is_binary(text) do
    if contains_credential?(text), do: "[Credential-bearing source text withheld]", else: text
  end

  def redact_untrusted_text(_text), do: ""

  @doc "Withhold Bearer credential spans from source text."
  # Text carrying any other credential stays raw, so that credential still
  # rejects; rewriting must never split another pattern's match.
  @spec withhold_bearer_credentials(binary()) :: binary()
  def withhold_bearer_credentials(text) when is_binary(text) do
    if non_bearer_credential?(text),
      do: text,
      else: Regex.replace(@bearer_credential, text, @bearer_withheld)
  end

  @doc "True when any string nested in `value` carries a credential."
  @spec contains_credential?(term()) :: boolean()
  def contains_credential?(value) do
    Enum.any?(collect_strings(value), fn text ->
      Regex.match?(@credential_assignment, text) or
        Enum.any?(@credential_literal_patterns, &Regex.match?(&1, text)) or
        credential_url?(text)
    end)
  end

  @doc """
  Sanitizes a URL for operational display by stripping `userinfo` and
  `fragment` and redacting secret-like query parameters.
  """
  @spec sanitize_url(term(), [String.t()]) :: term()
  def sanitize_url(url, extra_keys \\ [])

  def sanitize_url(nil, _extra_keys), do: nil

  def sanitize_url(url, extra_keys) when is_binary(url) do
    uri = URI.parse(url)
    extra = Enum.map(extra_keys, &normalize_key/1)

    query =
      if is_binary(uri.query) do
        uri.query
        |> URI.decode_query()
        |> Map.new(fn {key, value} ->
          if credential_query_key?(key, extra), do: {key, "[REDACTED]"}, else: {key, value}
        end)
        |> URI.encode_query()
      else
        uri.query
      end

    cleaned = %{uri | userinfo: nil, fragment: nil, query: query}

    if cleaned == uri do
      url
    else
      URI.to_string(cleaned)
    end
  rescue
    _ -> "[REDACTED_URL]"
  end

  def sanitize_url(value, _extra_keys), do: value

  defp non_bearer_credential?(text) do
    Regex.match?(@credential_assignment, text) or
      Enum.any?(tl(@credential_literal_patterns), &Regex.match?(&1, text)) or
      credential_url?(text)
  end

  defp collect_strings(value) when is_map(value),
    do: value |> Map.values() |> Enum.flat_map(&collect_strings/1)

  defp collect_strings(value) when is_list(value), do: Enum.flat_map(value, &collect_strings/1)
  defp collect_strings(value) when is_binary(value), do: [value]
  defp collect_strings(_value), do: []

  # Keep the existing no-credentials boundary when ordinary URLs remain visible.
  # URL userinfo and signed query values grant access, unlike a normal source link.
  defp credential_url?(text) do
    Enum.any?(Regex.scan(@raw_uri, text, capture: :first), fn [url] ->
      uri = URI.parse(url)

      not is_nil(uri.userinfo) or
        Enum.any?([uri.query, uri.fragment], &credential_url_query?/1)
    end)
  rescue
    ArgumentError -> true
  end

  defp credential_url_query?(nil), do: false

  defp credential_url_query?(query) do
    Enum.any?(URI.query_decoder(query), fn {key, value} ->
      credential_query_key?(key, []) and value not in [nil, ""]
    end)
  end

  defp credential_query_key?(key, extra) do
    normalized = normalize_key(key)
    normalized in @credential_url_keys or normalized in extra
  end

  defp normalize_key(key) do
    key |> to_string() |> String.downcase()
  end
end
